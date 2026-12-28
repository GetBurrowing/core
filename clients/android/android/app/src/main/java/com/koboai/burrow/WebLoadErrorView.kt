package com.koboai.burrow

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.drawable.GradientDrawable
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.content.ContextCompat
import androidx.core.content.res.ResourcesCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.updatePadding

/** What the load-error view's buttons reach in the shell ([MainActivity]). */
interface LoadErrorShell {
    /** Load [url] again in the WebView. */
    fun reloadFailed(url: String)

    /** Start the current install again from a fresh handoff. */
    fun relaunch()

    /** End a sign-out whose `/auth/logout` failed: the picker. */
    fun finishFailedSignOut()

    /** The picker, remembering the current install (the launcher's "Switch install"). */
    fun presentSwitchPicker()
}

/**
 * A full-screen message over the WebView: one line of copy in the middle,
 * buttons at the bottom. It is laid over the WebView the way
 * [InstallPickerView] is, so neither Chromium's own error page nor the blank
 * cover is the last thing a person sees.
 */
@SuppressLint("ViewConstructor")
abstract class ShellNoticeView(
    context: Context,
    copy: String,
    icon: Int?,
) : FrameLayout(context) {
    val message: TextView
    private val content: LinearLayout

    init {
        setBackgroundColor(color(R.color.burrow_surface))
        isClickable = true // nothing under the view takes a tap
        ViewCompat.setOnApplyWindowInsetsListener(this) { view, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            view.updatePadding(left = bars.left, top = bars.top, right = bars.right, bottom = bars.bottom)
            insets
        }

        content =
            LinearLayout(context).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(16), 0, dp(16), dp(16))
            }
        content.addView(View(context), LinearLayout.LayoutParams(MATCH, 0, 1f))
        if (icon != null) {
            content.addView(
                ImageView(context).apply {
                    setImageResource(icon)
                    importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
                },
                LinearLayout.LayoutParams(dp(40), dp(40)).apply {
                    gravity = Gravity.CENTER_HORIZONTAL
                    bottomMargin = dp(16)
                },
            )
        }
        message =
            TextView(context).apply {
                text = copy
                typeface = ResourcesCompat.getFont(context, R.font.public_sans)
                fontVariationSettings = "'wght' 600"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
                setTextColor(color(R.color.burrow_on_surface))
                gravity = Gravity.CENTER
            }
        content.addView(message, LinearLayout.LayoutParams(MATCH, WRAP))
        content.addView(View(context), LinearLayout.LayoutParams(MATCH, 0, 1f))
        addView(content, LayoutParams(MATCH, MATCH))
    }

    protected fun addButton(
        label: Int,
        primary: Boolean,
        last: Boolean = false,
        onClick: () -> Unit,
    ): FrameLayout {
        val button = button(label, primary, onClick)
        content.addView(button, LinearLayout.LayoutParams(MATCH, WRAP).apply { if (!last) bottomMargin = dp(8) })
        return button
    }

    private fun button(
        label: Int,
        primary: Boolean,
        onClick: () -> Unit,
    ): FrameLayout {
        val button =
            FrameLayout(context).apply {
                minimumHeight = dp(MIN_TOUCH_DP)
                isClickable = true
                isFocusable = true
                contentDescription = context.getString(label)
                background =
                    GradientDrawable().apply {
                        cornerRadius = dp(RADIUS_FIELD).toFloat()
                        setColor(color(if (primary) R.color.burrow_primary else R.color.burrow_surface))
                        if (!primary) setStroke(dp(1), color(R.color.burrow_border))
                    }
                setOnClickListener { onClick() }
            }
        val text =
            TextView(context).apply {
                text = context.getString(label)
                typeface = ResourcesCompat.getFont(context, R.font.public_sans)
                fontVariationSettings = "'wght' 700"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 17f)
                setTextColor(color(if (primary) R.color.burrow_on_primary else R.color.burrow_on_surface))
                gravity = Gravity.CENTER
                importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            }
        button.addView(text, LayoutParams(MATCH, dp(MIN_TOUCH_DP)))
        return button
    }

    private fun color(res: Int) = ContextCompat.getColor(context, res)

    private fun dp(value: Int) = (value * resources.displayMetrics.density).toInt()

    companion object {
        const val MIN_TOUCH_DP = 48
        private const val RADIUS_FIELD = 10
        private const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
        private const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT
    }
}

/**
 * The shell's load-error view: one line of copy, Retry and Switch install
 * ([WebLoadError] decides when it shows and what Retry does). The copy is
 * the iOS `WebLoadErrorView`'s, verbatim, in strings.xml.
 */
@SuppressLint("ViewConstructor")
class WebLoadErrorView(
    context: Context,
    val action: RetryAction,
    private val shell: LoadErrorShell,
) : ShellNoticeView(context, context.getString(R.string.web_load_error), icon = null) {
    val retryButton = addButton(R.string.web_load_retry, primary = true) { retry(action, shell) }
    val switchButton = addButton(R.string.web_load_switch_install, primary = false, last = true) { shell.presentSwitchPicker() }

    init {
        tag = TAG
    }

    companion object {
        const val TAG = "web-load-error"

        /** Retry: never re-issues a sign-out ([RetryAction]). */
        fun retry(
            action: RetryAction,
            shell: LoadErrorShell,
        ) {
            when (action) {
                is RetryAction.Reload -> shell.reloadFailed(action.url)
                RetryAction.Relaunch -> shell.relaunch()
                RetryAction.FinishSignOut -> shell.finishFailedSignOut()
            }
        }
    }
}

/**
 * The install picker's "can't reach" screen, for a signed-in install that
 * can't be opened while [InstallOpener] keeps trying (task 01a2acb1; iOS
 * `CantReachView`). The bearer is kept, so "Sign in again" is the way out
 * when it really is broken.
 */
@SuppressLint("ViewConstructor")
class CantReachView(
    context: Context,
    host: String,
    tryAgain: () -> Unit,
    chooseAnother: () -> Unit,
    signInAgain: () -> Unit,
) : ShellNoticeView(context, context.getString(R.string.cant_reach, host), R.drawable.ic_signal_slash) {
    val tryAgainButton = addButton(R.string.try_again, primary = true, onClick = tryAgain)
    val chooseAnotherButton = addButton(R.string.choose_another, primary = false, onClick = chooseAnother)
    val signInAgainButton = addButton(R.string.sign_in_again, primary = false, last = true, onClick = signInAgain)
}
