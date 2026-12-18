package com.follow.clash.common

import java.util.concurrent.atomic.AtomicReference

/**
 * Every request mints a fresh [Token]. Work that was started for an older token is obsolete once a
 * newer request arrives, so callers check [isCurrent] before applying a result and roll back with
 * [resetToStopped], which only wins while the token is still the latest one.
 */
class RunIntentArbiter(initialRunning: Boolean = false) {
    class Token internal constructor(
        val running: Boolean,
        val generation: Any = Any(),
    )

    private val latest = AtomicReference(Token(initialRunning))

    val isRunningRequested: Boolean
        get() = latest.get().running

    fun current(): Token = latest.get()

    // A restart can supersede the queued stop before it executes. Even then
    // it must bind a new service instead of adopting the pre-stop tunnel.
    fun request(running: Boolean): Token = latest.updateAndGet { previous ->
        if (running) Token(true, previous.generation) else Token(false)
    }

    fun isCurrent(token: Token): Boolean = latest.get() === token

    fun resetToStopped(token: Token): Boolean =
        latest.compareAndSet(token, Token(running = false))
}
