package vn.inviv.pyggsync.widget

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.util.TypedValue
import android.view.View
import android.widget.RemoteViews
import android.widget.RemoteViewsService
import vn.inviv.pyggsync.R

/** Supplies the two cards (Tasks, Usage) of the widget's StackView. */
class PyggWidgetService : RemoteViewsService() {
    override fun onGetViewFactory(intent: Intent): RemoteViewsFactory =
        Factory(applicationContext, intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID))

    private class Factory(private val context: Context, private val widgetId: Int) : RemoteViewsFactory {
        private var pages: List<Page> = emptyList()

        override fun onCreate() {}
        override fun onDestroy() {}
        override fun onDataSetChanged() {
            pages = WidgetModel.pages(PyggWidgetProvider.snapshot(context), System.currentTimeMillis())
        }
        override fun getCount() = pages.size
        override fun getLoadingView(): RemoteViews? = null
        override fun getViewTypeCount() = 1
        override fun getItemId(position: Int) = position.toLong()
        override fun hasStableIds() = true

        /**
         * Rows that fit. StackView draws the front card at roughly 80 % of
         * its own height (the rest shows the card behind), and the stack gets
         * the widget height minus the 48 dp footer and 16 dp padding. A card
         * spends ~92 dp on its title, headline and sub line, ~20 dp on
         * "+N more", and ~41 dp per row.
         */
        private fun rowsThatFit(): Int {
            val options = AppWidgetManager.getInstance(context).getAppWidgetOptions(widgetId)
            // Launchers report the portrait height as MAX and the landscape one as MIN.
            val portrait = context.resources.configuration.orientation == Configuration.ORIENTATION_PORTRAIT
            val height = options.getInt(if (portrait) AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT else AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 0)
                .takeIf { it > 0 } ?: 110
            val card = (height - 64) * 0.8
            return ((card - 92 - 20) / 41).toInt().coerceIn(0, 3)
        }

        private fun color(tone: Tone) = context.getColor(when (tone) {
            Tone.INK -> R.color.widget_ink
            Tone.MUTED -> R.color.widget_muted
            Tone.RUNNING -> R.color.widget_running
            Tone.WAITING -> R.color.widget_waiting
            Tone.FAILED -> R.color.widget_failed
        })

        override fun getViewAt(position: Int): RemoteViews {
            val page = pages.getOrNull(position) ?: return RemoteViews(context.packageName, R.layout.widget_page)
            val v = RemoteViews(context.packageName, R.layout.widget_page)
            v.setTextViewText(R.id.page_title, page.title)
            v.setImageViewResource(R.id.dot1, if (position == 0) R.drawable.widget_dot_on else R.drawable.widget_dot_off)
            v.setImageViewResource(R.id.dot2, if (position == 1) R.drawable.widget_dot_on else R.drawable.widget_dot_off)
            v.setTextViewText(R.id.headline, page.headline)
            v.setTextColor(R.id.headline, color(page.headlineTone))
            // Long words ("Status unknown") get a smaller size than a count or %.
            v.setTextViewTextSize(R.id.headline, TypedValue.COMPLEX_UNIT_SP, if (page.headline.length > 12) 20f else 26f)
            v.setTextViewText(R.id.sub, page.sub)
            v.setViewVisibility(R.id.sub, if (page.sub.isEmpty()) View.GONE else View.VISIBLE)

            for (bar in listOf(R.id.bar_ok, R.id.bar_warn, R.id.bar_bad)) v.setViewVisibility(bar, View.GONE)
            page.bar?.let {
                val id = when (it.tone) { Tone.FAILED -> R.id.bar_bad; Tone.WAITING -> R.id.bar_warn; else -> R.id.bar_ok }
                v.setViewVisibility(id, View.VISIBLE)
                v.setProgressBar(id, 100, it.percent, false)
            }

            val fit = rowsThatFit().let { if (page.bar != null) (it - 1).coerceAtLeast(0) else it }
            val shown = page.rows.take(fit)
            val rowIds = listOf(
                Triple(R.id.row1, R.id.row1_title, R.id.row1_value) to R.id.row1_detail,
                Triple(R.id.row2, R.id.row2_title, R.id.row2_value) to R.id.row2_detail,
                Triple(R.id.row3, R.id.row3_title, R.id.row3_value) to R.id.row3_detail,
            )
            for ((i, ids) in rowIds.withIndex()) {
                val (box, title, value) = ids.first
                val row = shown.getOrNull(i)
                v.setViewVisibility(box, if (row == null) View.GONE else View.VISIBLE)
                if (row == null) continue
                v.setTextViewText(title, row.title)
                v.setTextViewText(value, row.value)
                v.setTextColor(value, color(row.valueTone))
                v.setTextViewText(ids.second, row.detail)
                v.setViewVisibility(ids.second, if (row.detail.isEmpty()) View.GONE else View.VISIBLE)
            }
            // With rows shown, the sub line repeats the first row: say the
            // offline/PC context instead, or nothing.
            if (shown.isNotEmpty() && page.title == "Tasks" && page.sub == "${shown[0].title} · ${shown[0].value}") {
                v.setViewVisibility(R.id.sub, View.GONE)
            }
            val hidden = page.rows.size - shown.size + page.extra
            val more = if (hidden > 0 && fit > 0) "+$hidden more" else ""
            v.setTextViewText(R.id.more, more)
            v.setViewVisibility(R.id.more, if (more.isEmpty()) View.GONE else View.VISIBLE)

            v.setOnClickFillInIntent(R.id.page_root, Intent().setData(Uri.parse("pyggsync://widget${page.link}")))
            return v
        }
    }
}
