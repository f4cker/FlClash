#import "UpdateInstaller.h"

#import <errno.h>
#import <fcntl.h>
#import <os/log.h>
#import <spawn.h>
#import <stdio.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <time.h>
#import <unistd.h>

#import "../Shared/HelperTrust.h"
#import "../Shared/LauncherStatus.h"

extern char **environ;

static NSString * const FCUpdateStagingPrefix = @".Flash-update-";
static NSString * const FCUpdateBundleName = @"Flash.app";
// Written into a staging directory when it is created; cleanup deletes only directories that carry it.
static NSString * const FCUpdateStagingMarker = @".flash-update-staging";
// Replaces the staging marker from just before the swap until the installed app passed its checks: until then the
// directory may hold the only good copy of the previous app, so cleanup never deletes it on the marker alone. It
// records the candidate's build and seal (cdhash); cleanup deletes the directory only when it still holds exactly that.
static NSString * const FCUpdateRollbackMarker = @".flash-update-rollback";
static NSString * const FCUpdateRescueRecord = @"last-failed-update.json";

static NSDictionary *FCUpdateAnswer(NSString *code, NSString *detail) {
    return @{@"code": code, @"detail": detail ?: @""};
}

static os_log_t FCUpdaterLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.layoute.flash", "updater"); });
    return log;
}

static uint64_t FCUpdateNow(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

// One line per step with its milliseconds, read with `log show --predicate 'subsystem == "com.layoute.flash"'`.
static void FCUpdateLogStep(const char *step, uint64_t start, NSDictionary *answer) {
    os_log(FCUpdaterLog(), "step=%{public}s ms=%llu code=%{public}@ detail=%{private}@", step,
        (unsigned long long)((FCUpdateNow() - start) / 1000000), answer[@"code"] ?: @"ok", answer[@"detail"] ?: @"");
}

static NSString *FCUpdateCoreTrust(NSString *bundle, NSString *appTrust) {
    if (![appTrust isEqualToString:@"trusted"]) return appTrust;
    return FCCheckStatic([bundle stringByAppendingPathComponent:FCCoreRelativePath], FCCoreIdentifier) ? @"trusted" : @"core";
}

static NSString *FCUpdateDefaultCandidateTrust(NSString *bundle) {
    return FCUpdateCoreTrust(bundle, FCGUICandidateTrust(bundle));
}

static NSString *FCUpdateDefaultInstalledTrust(NSString *bundle) {
    return FCUpdateCoreTrust(bundle, FCGUIBundleTrust(bundle));
}

static BOOL FCUpdateDefaultHelperTrust(NSString *helper) {
    return FCCheckStatic(helper, FCHelperIdentifier);
}

NSString *FCUpdateInstalledBundle(void) {
    return FCGUIBundle;
}

static int FCUpdateRenameSwap(const char *from, const char *to) {
    return renamex_np(from, to, RENAME_SWAP);
}

NSString *FCUpdateRescueDirectory(void) {
    static NSString *directory;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES)
            .firstObject ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
        directory = [support stringByAppendingPathComponent:@"Flash/update-rescue"];
    });
    return directory;
}

FCUpdatePolicy FCUpdateDefaultPolicy(void) {
    return (FCUpdatePolicy){FCUpdateDefaultCandidateTrust, FCUpdateDefaultInstalledTrust, FCUpdateDefaultHelperTrust,
        (__bridge CFStringRef)FCLauncherStatusDirectory, 0, FCUpdateRenameSwap,
        (__bridge CFStringRef)FCUpdateRescueDirectory()};
}

// The launcher's rule (Launcher/main.c): an unsigned decimal without sign, space or leading zero.
static BOOL FCUpdateBuildNumber(id value, uint64_t *build) {
    if ([value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
        !CFNumberIsFloatType((__bridge CFNumberRef)value)) value = [value stringValue];
    if (![value isKindOfClass:NSString.class] || [value length] == 0 || [value length] > 18 ||
        [value hasPrefix:@"0"] ||
        [value rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound ||
        ![value canBeConvertedToEncoding:NSASCIIStringEncoding]) return NO;
    *build = strtoull([value UTF8String], NULL, 10);
    return YES;
}

static NSDictionary *FCUpdateInfo(NSString *bundle) {
    id info = [NSDictionary dictionaryWithContentsOfFile:[bundle stringByAppendingPathComponent:@"Contents/Info.plist"]];
    return [info isKindOfClass:NSDictionary.class] ? info : nil;
}

static BOOL FCUpdateAppBuild(NSString *bundle, uint64_t *build) {
    return FCUpdateBuildNumber(FCUpdateInfo(bundle)[@"CFBundleVersion"], build);
}

// The CFBundleVersion the launcher compares: the helper's Info.plist as bound into its signature.
static BOOL FCUpdateHelperBuild(NSString *bundle, uint64_t *build) {
    NSString *path = [bundle stringByAppendingPathComponent:FCHelperRelativePath];
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], 0, &code)) return NO;
    CFDictionaryRef information = NULL;
    OSStatus status = SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &information);
    CFRelease(code);
    if (status) return NO;
    NSDictionary *info = CFBridgingRelease(information);
    NSDictionary *plist = info[(__bridge NSString *)kSecCodeInfoPList];
    return [plist isKindOfClass:NSDictionary.class] && FCUpdateBuildNumber(plist[@"CFBundleVersion"], build);
}

static NSData *FCUpdateLauncher(NSString *bundle) {
    NSString *path = [bundle stringByAppendingPathComponent:FCLauncherRelativePath];
    struct stat state;
    if (lstat(path.fileSystemRepresentation, &state) || !S_ISREG(state.st_mode)) return nil;
    return [NSData dataWithContentsOfFile:path options:NSDataReadingUncached error:nil];
}

// Everything that must hold for `candidate` to replace `target`. `expected` keys are optional; when present they
// must match. Sets *recordUnreadable when the launcher reports its version record as unreadable.
static NSDictionary *FCUpdateCheckCandidate(NSString *candidate, NSString *target, NSDictionary *expected,
    FCUpdatePolicy policy, BOOL *recordUnreadable) {
    NSString *trust = policy.candidateTrust(candidate);
    if (![trust isEqualToString:@"trusted"]) return FCUpdateAnswer(@"rejected", [@"app signature: " stringByAppendingString:trust]);
    NSDictionary *info = FCUpdateInfo(candidate);
    uint64_t build = 0, installedBuild = 0, helperBuild = 0, installedHelperBuild = 0, expectedBuild = 0;
    if (![info[@"CFBundleIdentifier"] isEqual:FCClientIdentifier] || !FCUpdateBuildNumber(info[@"CFBundleVersion"], &build))
        return FCUpdateAnswer(@"rejected", @"app Info.plist");
    if (expected[@"version"] && ![info[@"CFBundleShortVersionString"] isEqual:expected[@"version"]])
        return FCUpdateAnswer(@"rejected", @"version differs from the manifest");
    if (expected[@"channel"] && ![info[@"FlashReleaseChannel"] isEqual:expected[@"channel"]])
        return FCUpdateAnswer(@"rejected", @"channel differs from the manifest");
    if (expected[@"releaseVersion"] && ![info[@"FlashReleaseVersion"] isEqual:expected[@"releaseVersion"]])
        return FCUpdateAnswer(@"rejected", @"release version differs from the manifest");
    if (expected[@"build"] && (!FCUpdateBuildNumber(expected[@"build"], &expectedBuild) || expectedBuild != build))
        return FCUpdateAnswer(@"rejected", @"build differs from the manifest");
    if (!FCUpdateAppBuild(target, &installedBuild)) return FCUpdateAnswer(@"failed", @"installed build unreadable");
    if (build <= installedBuild)
        return FCUpdateAnswer(@"notNewer", [NSString stringWithFormat:@"build %llu, installed %llu", build, installedBuild]);
    if (!FCBundledDaemonPresent(candidate)) return FCUpdateAnswer(@"rejected", @"daemon layout");
    NSData *launcher = FCUpdateLauncher(candidate), *installedLauncher = FCUpdateLauncher(target);
    if (!launcher || !installedLauncher || ![launcher isEqualToData:installedLauncher])
        return FCUpdateAnswer(@"launcherChanged", @"FlashHelperLauncher differs from the installed one");
    if (!policy.helperTrust([candidate stringByAppendingPathComponent:FCHelperRelativePath]) ||
        !FCUpdateHelperBuild(candidate, &helperBuild))
        return FCUpdateAnswer(@"rejected", @"helper signature");
    if (expected[@"helperBuild"] && (!FCUpdateBuildNumber(expected[@"helperBuild"], &expectedBuild) ||
            expectedBuild != helperBuild))
        return FCUpdateAnswer(@"rejected", @"helper build differs from the manifest");
    if (FCUpdateHelperBuild(target, &installedHelperBuild) && helperBuild <= installedHelperBuild)
        return FCUpdateAnswer(@"helperOlder",
            [NSString stringWithFormat:@"helper %llu, installed %llu", helperBuild, installedHelperBuild]);
    NSString *problem = nil;
    NSDictionary *status = FCReadLauncherStatus((__bridge NSString *)policy.launcherStatusDirectory, policy.launcherStatusOwner, &problem);
    id recorded = status[@"recordedVersion"];
    if (FCLauncherNumber(recorded) && helperBuild < [recorded unsignedLongLongValue])
        return FCUpdateAnswer(@"helperOlder",
            [NSString stringWithFormat:@"helper %llu, highest run %@", helperBuild, recorded]);
    *recordUnreadable = [status[@"result"] isEqual:@"version_unreadable"];
    return nil;
}

static int FCUpdateRun(NSArray<NSString *> *arguments) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    char **argv = calloc(arguments.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < arguments.count; i++) argv[i] = (char *)arguments[i].fileSystemRepresentation;
    pid_t pid = 0;
    int spawned = posix_spawn(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    free(argv);
    if (spawned) return -1;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static BOOL FCUpdateUnpack(NSString *archive, NSString *directory) {
    if (FCUpdateRun(@[@"/usr/bin/ditto", @"-x", @"-k", archive, directory])) return NO;
    NSMutableArray *contents = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:nil] mutableCopy];
    [contents removeObject:FCUpdateStagingMarker];
    struct stat state;
    NSString *bundle = [directory stringByAppendingPathComponent:FCUpdateBundleName];
    return [contents isEqualToArray:@[FCUpdateBundleName]] && lstat(bundle.fileSystemRepresentation, &state) == 0 &&
        S_ISDIR(state.st_mode);
}

static BOOL FCUpdateCanonicalDirectory(NSString *path) {
    char canonical[PATH_MAX];
    struct stat state;
    return realpath(path.fileSystemRepresentation, canonical) && [@(canonical) isEqualToString:path] &&
        lstat(canonical, &state) == 0 && S_ISDIR(state.st_mode);
}

static NSString *FCUpdateMarkerPath(NSString *directory) {
    return [directory stringByAppendingPathComponent:FCUpdateStagingMarker];
}

static NSString *FCUpdateRollbackMarkerPath(NSString *directory) {
    return [directory stringByAppendingPathComponent:FCUpdateRollbackMarker];
}

static BOOL FCUpdateHoldForRollback(NSString *directory, NSString *candidate, uint64_t build) {
    NSData *seal = FCUpdateCandidateSeal(candidate);
    NSData *identity = [NSJSONSerialization dataWithJSONObject:@{@"build": @(build),
        @"seal": [seal base64EncodedStringWithOptions:0] ?: @""} options:0 error:nil];
    int descriptor = open(FCUpdateMarkerPath(directory).fileSystemRepresentation, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC);
    if (descriptor < 0) return NO;
    BOOL written = write(descriptor, identity.bytes, identity.length) == (ssize_t)identity.length && fsync(descriptor) == 0;
    close(descriptor);
    return written && rename(FCUpdateMarkerPath(directory).fileSystemRepresentation,
        FCUpdateRollbackMarkerPath(directory).fileSystemRepresentation) == 0;
}

static NSDictionary *FCUpdateRollbackIdentity(NSString *directory) {
    int descriptor = open(FCUpdateRollbackMarkerPath(directory).fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (descriptor < 0) return nil;
    struct stat state;
    NSFileHandle *file = [[NSFileHandle alloc] initWithFileDescriptor:descriptor closeOnDealloc:YES];
    if (fstat(descriptor, &state) || !S_ISREG(state.st_mode) || state.st_uid != getuid() || state.st_size > 4096) return nil;
    id identity = [NSJSONSerialization JSONObjectWithData:[file readDataToEndOfFile] options:0 error:nil];
    return [identity isKindOfClass:NSDictionary.class] ? identity : nil;
}

// `kept` is the very candidate recorded at hold time: same build and same seal.
static BOOL FCUpdateKeptIsCandidate(NSString *kept, NSDictionary *identity) {
    uint64_t build = 0, recorded = 0;
    id text = identity[@"seal"];
    NSData *seal = [text isKindOfClass:NSString.class] ? [[NSData alloc] initWithBase64EncodedString:text options:0] : nil;
    return seal.length && FCUpdateBuildNumber(identity[@"build"], &recorded) && FCUpdateAppBuild(kept, &build) &&
        build == recorded && [FCUpdateCandidateSeal(kept) isEqualToData:seal];
}

static void FCUpdateReleaseRollback(NSString *directory) {
    rename(FCUpdateRollbackMarkerPath(directory).fileSystemRepresentation, FCUpdateMarkerPath(directory).fileSystemRepresentation);
}

static BOOL FCUpdateMark(NSString *directory) {
    int descriptor = open(FCUpdateMarkerPath(directory).fileSystemRepresentation,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (descriptor < 0) return NO;
    close(descriptor);
    return YES;
}

static BOOL FCUpdateMarked(NSString *directory) {
    struct stat state;
    return lstat(FCUpdateMarkerPath(directory).fileSystemRepresentation, &state) == 0 && S_ISREG(state.st_mode) &&
        state.st_uid == getuid();
}

static BOOL FCUpdateRollbackHeld(NSString *directory) {
    struct stat state;
    return lstat(FCUpdateRollbackMarkerPath(directory).fileSystemRepresentation, &state) == 0 && S_ISREG(state.st_mode) &&
        state.st_uid == getuid();
}

static BOOL FCUpdatePermissionError(int error) {
    return error == EACCES || error == EPERM || error == EROFS;
}

static NSDictionary *FCUpdatePrepareChecked(NSString *archive, NSDictionary *expected, NSString *target, FCUpdatePolicy policy) {
    uint64_t size = 0, build = 0, installedBuild = 0;
    NSString *sha256 = expected[@"sha256"];
    if (![sha256 isKindOfClass:NSString.class] || !FCUpdateBuildNumber(expected[@"size"], &size) ||
        !FCUpdateBuildNumber(expected[@"build"], &build) || ![expected[@"version"] isKindOfClass:NSString.class])
        return FCUpdateAnswer(@"rejected", @"manifest values");
    struct stat state;
    if (lstat(archive.fileSystemRepresentation, &state) || !S_ISREG(state.st_mode) || (uint64_t)state.st_size != size)
        return FCUpdateAnswer(@"rejected", @"archive size");
    uint64_t hashing = FCUpdateNow();
    BOOL hashed = [FCSHA256(archive) isEqualToString:sha256];
    FCUpdateLogStep("prepare.sha256", hashing, hashed ? nil : FCUpdateAnswer(@"rejected", @"archive sha256"));
    if (!hashed) return FCUpdateAnswer(@"rejected", @"archive sha256");
    if (!FCUpdateCanonicalDirectory(target)) return FCUpdateAnswer(@"notInApplications", @"target not canonical");
    if (!FCUpdateAppBuild(target, &installedBuild)) return FCUpdateAnswer(@"failed", @"installed build unreadable");
    if (build <= installedBuild)
        return FCUpdateAnswer(@"notNewer", [NSString stringWithFormat:@"build %llu, installed %llu", build, installedBuild]);
    NSString *parent = target.stringByDeletingLastPathComponent;
    if (access(parent.fileSystemRepresentation, W_OK)) return FCUpdateAnswer(@"notWritable", @(strerror(errno)));
    NSString *pattern = [parent stringByAppendingPathComponent:[FCUpdateStagingPrefix stringByAppendingString:@"XXXXXX"]];
    char staging[PATH_MAX];
    strlcpy(staging, pattern.fileSystemRepresentation, sizeof(staging));
    if (!mkdtemp(staging)) {
        int error = errno;
        return FCUpdateAnswer(FCUpdatePermissionError(error) ? @"notWritable" : @"failed", @(strerror(error)));
    }
    NSString *directory = @(staging);
    if (!FCUpdateMark(directory)) {
        int error = errno;
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
        return FCUpdateAnswer(@"failed", [@"staging marker: " stringByAppendingString:@(strerror(error))]);
    }
    NSString *candidate = [directory stringByAppendingPathComponent:FCUpdateBundleName];
    uint64_t unpacking = FCUpdateNow();
    BOOL unpacked = FCUpdateUnpack(archive, directory);
    FCUpdateLogStep("prepare.unpack", unpacking, unpacked ? nil : FCUpdateAnswer(@"unpackFailed", @"ditto"));
    if (!unpacked) {
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
        return FCUpdateAnswer(@"unpackFailed", @"ditto");
    }
    BOOL recordUnreadable = NO;
    uint64_t checking = FCUpdateNow();
    NSDictionary *refused = FCUpdateCheckCandidate(candidate, target, expected, policy, &recordUnreadable);
    FCUpdateLogStep("prepare.check", checking, refused);
    if (refused) {
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
        return refused;
    }
    return @{@"code": @"ok", @"staged": candidate, @"recordUnreadable": @(recordUnreadable)};
}

static BOOL FCUpdateStagedPath(NSString *staged, NSString *target) {
    NSString *directory = staged.stringByDeletingLastPathComponent;
    struct stat state;
    return [staged.lastPathComponent isEqualToString:FCUpdateBundleName] &&
        [directory.lastPathComponent hasPrefix:FCUpdateStagingPrefix] &&
        [directory.stringByDeletingLastPathComponent isEqualToString:target.stringByDeletingLastPathComponent] &&
        FCUpdateCanonicalDirectory(directory) && lstat(directory.fileSystemRepresentation, &state) == 0 &&
        state.st_uid == getuid() && (state.st_mode & 077) == 0 && FCUpdateMarked(directory) &&
        FCUpdateCanonicalDirectory(staged);
}

static void FCUpdateWriteRecord(NSString *rescueDirectory, NSDictionary *entry) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:entry options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
        error:nil];
    [json writeToFile:[rescueDirectory stringByAppendingPathComponent:FCUpdateRescueRecord] atomically:YES];
    NSString *stamp = [entry[@"date"] stringByReplacingOccurrencesOfString:@":" withString:@""];
    for (int i = 1; i < 100; i++) {
        NSString *name = [NSString stringWithFormat:i == 1 ? @"failed-update-%@.json" : @"failed-update-%@-%d.json", stamp, i];
        if ([json writeToFile:[rescueDirectory stringByAppendingPathComponent:name] options:NSDataWritingWithoutOverwriting
                error:nil]) break;
    }
}

static BOOL FCUpdateUnmark(NSString *staging) {
    return (unlink(FCUpdateMarkerPath(staging).fileSystemRepresentation) == 0 || errno == ENOENT) &&
        (unlink(FCUpdateRollbackMarkerPath(staging).fileSystemRepresentation) == 0 || errno == ENOENT);
}

// The previous app could not be swapped back: unmark its staging directory first (whatever happens next, no
// cleanup deletes it), then move it under `rescueDirectory` without replacing anything there.
static NSDictionary *FCUpdateRescue(NSString *previous, NSString *rescueDirectory, NSDictionary *record) {
    NSString *staging = previous.stringByDeletingLastPathComponent;
    BOOL unmarked = FCUpdateUnmark(staging);
    uint64_t build = 0;
    NSString *name = FCUpdateAppBuild(previous, &build) ? [NSString stringWithFormat:@"Flash-%llu", build] : @"Flash-previous";
    NSString *rescued = previous;
    NSString *moveError = @"";
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:rescueDirectory withIntermediateDirectories:YES
            attributes:@{NSFilePosixPermissions: @0700} error:&error]) {
        moveError = error.localizedDescription ?: @"rescue directory";
    } else {
        for (int i = 1; i < 100; i++) {
            NSString *file = i == 1 ? name : [NSString stringWithFormat:@"%@-%d", name, i];
            NSString *destination = [rescueDirectory stringByAppendingPathComponent:[file stringByAppendingPathExtension:@"app"]];
            if (renamex_np(previous.fileSystemRepresentation, destination.fileSystemRepresentation, RENAME_EXCL) == 0) {
                rescued = destination;
                rmdir(staging.fileSystemRepresentation);
                break;
            }
            if (errno != EEXIST) {
                moveError = @(strerror(errno));
                break;
            }
        }
    }
    BOOL moved = rescued != previous;
    uint64_t found = 0;
    struct stat state;
    BOOL verified = build && lstat(rescued.fileSystemRepresentation, &state) == 0 && S_ISDIR(state.st_mode) &&
        FCUpdateAppBuild(rescued, &found) && found == build;
    NSMutableDictionary *entry = [record mutableCopy];
    entry[@"date"] = [[NSISO8601DateFormatter new] stringFromDate:NSDate.date];
    entry[@"previousApp"] = rescued;
    entry[@"previousBuild"] = @(build);
    entry[@"moved"] = @(moved);
    entry[@"verified"] = @(verified);
    if (!moved) entry[@"moveError"] = moveError;
    if (!unmarked) entry[@"markerError"] = @(strerror(errno));
    FCUpdateWriteRecord(rescueDirectory, entry);
    return @{@"rescued": rescued, @"rescueMoved": @(moved), @"rescueVerified": @(verified), @"rescueError": moveError};
}

static NSDictionary *FCUpdateInstallChecked(NSString *staged, NSString *target, NSDictionary *expected, FCUpdatePolicy policy) {
    if (!FCUpdateCanonicalDirectory(target)) return FCUpdateAnswer(@"notInApplications", @"target not canonical");
    if (!FCUpdateStagedPath(staged, target)) return FCUpdateAnswer(@"rejected", @"staged path");
    BOOL recordUnreadable = NO;
    NSDictionary *refused = FCUpdateCheckCandidate(staged, target, expected, policy, &recordUnreadable);
    if (refused) return refused;
    uint64_t build = 0;
    NSData *launcher = FCUpdateLauncher(target);
    if (!FCUpdateAppBuild(staged, &build) || !launcher) return FCUpdateAnswer(@"failed", @"staged app unreadable");
    NSString *staging = staged.stringByDeletingLastPathComponent;
    if (!FCUpdateHoldForRollback(staging, staged, build))
        return FCUpdateAnswer(@"failed", [@"rollback marker: " stringByAppendingString:@(strerror(errno))]);
    uint64_t swapping = FCUpdateNow();
    int swapped = policy.swap(staged.fileSystemRepresentation, target.fileSystemRepresentation);
    int error = swapped ? errno : 0;
    FCUpdateLogStep("install.swap", swapping, swapped ? FCUpdateAnswer(@"swapFailed", @(strerror(error))) : nil);
    if (swapped) {
        FCUpdateReleaseRollback(staging);
        return FCUpdateAnswer(FCUpdatePermissionError(error) ? @"notWritable" : @"swapFailed", @(strerror(error)));
    }
    uint64_t installed = 0;
    NSString *trust = policy.installedTrust(target);
    NSString *problem = nil;
    if (![trust isEqualToString:@"trusted"]) problem = [@"installed app signature: " stringByAppendingString:trust];
    else if (!FCUpdateAppBuild(target, &installed) || installed != build) problem = @"installed build";
    else if (![FCUpdateLauncher(target) isEqualToData:launcher]) problem = @"installed launcher";
    if (!problem) {
        FCUpdateReleaseRollback(staging);
        return @{@"code": @"ok", @"replaced": staged};
    }
    if (policy.swap(staged.fileSystemRepresentation, target.fileSystemRepresentation) == 0) {
        FCUpdateReleaseRollback(staging);
        return FCUpdateAnswer(@"rolledBack", problem);
    }
    NSString *detail = [NSString stringWithFormat:@"%@; swap back: %s", problem, strerror(errno)];
    NSMutableDictionary *answer = [FCUpdateAnswer(@"rollbackFailed", detail) mutableCopy];
    [answer addEntriesFromDictionary:FCUpdateRescue(staged, (__bridge NSString *)policy.rescueDirectory,
        @{@"problem": detail, @"failedBuild": @(build), @"installedApp": target})];
    return answer;
}

typedef struct {
    BOOL known;
    dev_t device;
    ino_t inode;
    uint64_t build;
} FCUpdateSnapshot;

static FCUpdateSnapshot FCUpdateSnapshotOf(NSString *target) {
    struct stat state = {0};
    FCUpdateSnapshot snapshot = {NO, 0, 0, 0};
    snapshot.known = lstat(target.fileSystemRepresentation, &state) == 0 && S_ISDIR(state.st_mode) &&
        FCUpdateAppBuild(target, &snapshot.build);
    snapshot.device = state.st_dev;
    snapshot.inode = state.st_ino;
    return snapshot;
}

// `unchanged`: after a failure, the same directory (device and inode) with the same build is still at `target`.
static NSDictionary *FCUpdateNoteUnchanged(NSDictionary *answer, NSString *target, FCUpdateSnapshot before) {
    if ([answer[@"code"] isEqualToString:@"ok"]) return answer;
    FCUpdateSnapshot after = FCUpdateSnapshotOf(target);
    BOOL unchanged = before.known && after.known && before.device == after.device && before.inode == after.inode &&
        before.build == after.build;
    NSMutableDictionary *noted = [answer mutableCopy];
    noted[@"unchanged"] = @(unchanged);
    return noted;
}

NSDictionary *FCUpdatePrepare(NSString *archive, NSDictionary *expected, NSString *target, FCUpdatePolicy policy) {
    uint64_t start = FCUpdateNow();
    FCUpdateSnapshot before = FCUpdateSnapshotOf(target);
    NSDictionary *answer = FCUpdateNoteUnchanged(FCUpdatePrepareChecked(archive, expected, target, policy), target, before);
    FCUpdateLogStep("prepare", start, answer);
    return answer;
}

NSDictionary *FCUpdateInstall(NSString *staged, NSString *target, FCUpdatePolicy policy) {
    uint64_t start = FCUpdateNow();
    FCUpdateSnapshot before = FCUpdateSnapshotOf(target);
    NSDictionary *answer = FCUpdateNoteUnchanged(FCUpdateInstallChecked(staged, target, @{}, policy), target, before);
    FCUpdateLogStep("install", start, answer);
    return answer;
}

// An install stopped mid-way. Only the recorded candidate itself (never installed, or swapped back) is deleted; any
// other content may be the previous app: rescue it, or, without an app bundle to move, unmark it and keep it.
static void FCUpdateSettleInterrupted(NSString *path, NSString *target, NSString *rescueDirectory) {
    NSString *kept = [path stringByAppendingPathComponent:FCUpdateBundleName];
    struct stat state;
    BOOL bundle = lstat(kept.fileSystemRepresentation, &state) == 0 && S_ISDIR(state.st_mode);
    if (bundle && FCUpdateKeptIsCandidate(kept, FCUpdateRollbackIdentity(path))) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        return;
    }
    uint64_t installedBuild = 0;
    FCUpdateAppBuild(target, &installedBuild);
    NSDictionary *record = @{@"problem": @"update interrupted before it finished", @"installedBuild": @(installedBuild),
        @"installedApp": target};
    if (bundle) {
        FCUpdateRescue(kept, rescueDirectory, record);
        return;
    }
    BOOL unmarked = FCUpdateUnmark(path);
    NSMutableDictionary *entry = [record mutableCopy];
    [entry addEntriesFromDictionary:@{@"date": [[NSISO8601DateFormatter new] stringFromDate:NSDate.date],
        @"previousApp": path, @"moved": @NO, @"verified": @NO, @"moveError": @"no app bundle in the staging directory"}];
    if (!unmarked) entry[@"markerError"] = @(strerror(errno));
    [NSFileManager.defaultManager createDirectoryAtPath:rescueDirectory withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions: @0700} error:nil];
    FCUpdateWriteRecord(rescueDirectory, entry);
}

void FCUpdateCleanupKeeping(NSString *target, NSString *rescueDirectory) {
    NSString *parent = target.stringByDeletingLastPathComponent;
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:parent error:nil]) {
        if (![name hasPrefix:FCUpdateStagingPrefix]) continue;
        NSString *path = [parent stringByAppendingPathComponent:name];
        struct stat state;
        if (lstat(path.fileSystemRepresentation, &state) || !S_ISDIR(state.st_mode) || state.st_uid != getuid()) continue;
        if (FCUpdateRollbackHeld(path)) FCUpdateSettleInterrupted(path, target, rescueDirectory);
        else if (FCUpdateMarked(path)) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
}

void FCUpdateCleanup(NSString *target) {
    FCUpdateCleanupKeeping(target, FCUpdateRescueDirectory());
}

BOOL FCUpdateScheduleRelaunch(pid_t pid, NSString *target) {
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    const char *script = "i=0; while /bin/kill -0 \"$1\" 2>/dev/null && [ $i -lt 600 ]; do /bin/sleep 0.2; i=$((i+1)); done; "
        "exec /usr/bin/open \"$2\"";
    NSString *process = [NSString stringWithFormat:@"%d", pid];
    char *argv[] = {"/bin/sh", "-c", (char *)script, "sh", (char *)process.UTF8String,
        (char *)target.fileSystemRepresentation, NULL};
    pid_t child = 0;
    int spawned = posix_spawn(&child, "/bin/sh", &actions, &attributes, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    os_log(FCUpdaterLog(), "step=relaunch.scheduled spawned=%d", spawned);
    return spawned == 0;
}

NSString *FCUpdateUnpackForManualInstall(NSString *archive, NSString *version, NSString *directory) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.+-"];
    if (!version.length || version.length > 64 || [version rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound)
        return nil;
    NSString *base = [directory stringByAppendingPathComponent:[@"Flash-" stringByAppendingString:version]];
    NSString *destination = base;
    for (int i = 2; mkdir(destination.fileSystemRepresentation, 0755); i++) {
        if (errno != EEXIST || i > 99) return nil;
        destination = [NSString stringWithFormat:@"%@ (%d)", base, i];
    }
    if (!FCUpdateUnpack(archive, destination)) {
        [NSFileManager.defaultManager removeItemAtPath:destination error:nil];
        return nil;
    }
    return [destination stringByAppendingPathComponent:FCUpdateBundleName];
}


NSData *FCUpdateCandidateSeal(NSString *bundle) {
    SecStaticCodeRef code = NULL;
    CFDictionaryRef information = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:bundle], kSecCSDefaultFlags, &code) != errSecSuccess)
        return nil;
    OSStatus status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &information);
    CFRelease(code);
    if (status != errSecSuccess || !information) return nil;
    NSDictionary *values = CFBridgingRelease(information);
    id seal = values[(__bridge NSString *)kSecCodeInfoUnique];
    return [seal isKindOfClass:NSData.class] ? seal : nil;
}

NSDictionary *FCUpdateInstallExpected(NSString *staged, NSString *target, NSDictionary *expected, FCUpdatePolicy policy) {
    uint64_t start = FCUpdateNow();
    FCUpdateSnapshot before = FCUpdateSnapshotOf(target);
    NSDictionary *answer = FCUpdateNoteUnchanged(FCUpdateInstallChecked(staged, target, expected, policy), target, before);
    FCUpdateLogStep("install", start, answer);
    return answer;
}
