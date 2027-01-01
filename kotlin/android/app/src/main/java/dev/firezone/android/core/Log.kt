// Licensed under Apache 2.0 (C) 2026 Firezone, Inc.
package dev.firezone.android.core

import io.sentry.Sentry
import io.sentry.SentryAttribute
import io.sentry.SentryAttributes
import io.sentry.SentryLevel
import io.sentry.SentryLogLevel
import io.sentry.logger.SentryLogParameters

/**
 * Log wrapper that writes to both Android logcat and (when streaming is active)
 * Sentry structured logs.
 */
object Log {
    @Volatile
    private var isStreamingActive: () -> Boolean = { false }

    /** Sets the check that every log statement uses to decide whether to stream to Sentry. */
    fun setStreamingCheck(isActive: () -> Boolean) {
        isStreamingActive = isActive
    }

    fun v(
        tag: String,
        msg: String,
    ): Int =
        android.util.Log.v(tag, msg).also {
            sentryLog(SentryLogLevel.TRACE, tag, msg)
        }

    fun d(
        tag: String,
        msg: String,
    ): Int =
        android.util.Log.d(tag, msg).also {
            sentryLog(SentryLogLevel.DEBUG, tag, msg)
        }

    fun d(
        tag: String,
        msg: String,
        tr: Throwable,
    ): Int =
        android.util.Log.d(tag, msg, tr).also {
            sentryLog(SentryLogLevel.DEBUG, tag, "$msg\n${android.util.Log.getStackTraceString(tr)}")
        }

    fun i(
        tag: String,
        msg: String,
    ): Int =
        android.util.Log.i(tag, msg).also {
            sentryLog(SentryLogLevel.INFO, tag, msg)
        }

    fun w(
        tag: String,
        msg: String,
    ): Int =
        android.util.Log.w(tag, msg).also {
            Sentry.captureMessage("[$tag] $msg", SentryLevel.WARNING)
            sentryLog(SentryLogLevel.WARN, tag, msg)
        }

    fun w(
        tag: String,
        msg: String,
        tr: Throwable,
    ): Int =
        android.util.Log.w(tag, msg, tr).also {
            Sentry.captureException(tr) { scope -> scope.level = SentryLevel.WARNING }
            sentryLog(SentryLogLevel.WARN, tag, "$msg\n${android.util.Log.getStackTraceString(tr)}")
        }

    fun e(
        tag: String,
        msg: String,
    ): Int =
        android.util.Log.e(tag, msg).also {
            Sentry.captureMessage("[$tag] $msg", SentryLevel.ERROR)
            sentryLog(SentryLogLevel.ERROR, tag, msg)
        }

    fun e(
        tag: String,
        msg: String,
        tr: Throwable,
    ): Int =
        android.util.Log.e(tag, msg, tr).also {
            Sentry.captureException(tr)
            sentryLog(SentryLogLevel.ERROR, tag, "$msg\n${android.util.Log.getStackTraceString(tr)}")
        }

    private fun sentryLog(
        level: SentryLogLevel,
        tag: String,
        msg: String,
    ) {
        if (level == SentryLogLevel.TRACE) return
        if (!isStreamingActive()) return

        Sentry.logger().log(
            level,
            SentryLogParameters.create(SentryAttributes.of(SentryAttribute.stringAttribute("tag", tag))),
            msg,
        )
    }
}
