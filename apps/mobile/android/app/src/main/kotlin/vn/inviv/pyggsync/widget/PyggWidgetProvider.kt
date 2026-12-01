package vn.inviv.pyggsync.widget

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.View
import android.widget.RemoteViews
import es.antonborri.home_widget.HomeWidgetBackgroundIntent
import es.antonborri.home_widget.HomeWidgetLaunchIntent
import es.antonborri.home_widget.HomeWidgetPlugin
import vn.inviv.pyggsync.MainActivity
import vn.inviv.pyggsync.R

/**
 * The Pygg Sync home-screen widget: a StackView of two cards, Tasks and
 * Usage, that the user swipes between (or flips with the Switch button).
 * The name must match `androidWidgetName` in lib/core/home_widget_sync.dart.
 */
class PyggWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        for (id in ids) render(context, manager, id)
        // The data may be unchanged while its age label moved on.
        manager.notifyAppWidgetViewDataChanged(ids, R.id.pages)
        scheduleExpiry(context, ids)
    }

    /**
     * The 30-minute update period alone could leave a card looking live for
     * up to 30 minutes past its 15-minute cutoff. Wake once more when the
     * snapshot or the next usage reading expires. Inexact (no permission);
     * alarms do not survive a reboot, but launchers update widgets after one.
     */
    private fun scheduleExpiry(context: Context, ids: IntArray) {
        val s = snapshot(context) ?: return
        val now = System.currentTimeMillis()
        val expiries = mutableListOf(s.optLong("at") + WidgetModel.STALE_MS)
        s.optJSONArray("usage")?.let { u -> for (i in 0 until u.length()) u.optJSONObject(i)?.let { expiries += it.optLong("observedAt") + WidgetModel.STALE_MS } }
        val next = expiries.filter { it > now }.minOrNull()
        val update = Intent(context, PyggWidgetProvider::class.java).setAction(AppWidgetManager.ACTION_APPWIDGET_UPDATE)
            .putExtra(AppWidgetManager.EXTRA_APPWIDGET_IDS, ids)
        val pending = PendingIntent.getBroadcast(context, 0, update, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val alarms = context.getSystemService(AlarmManager::class.java) ?: return
        if (next == null) alarms.cancel(pending) else alarms.set(AlarmManager.RTC, next + 1_000L, pending)
    }

    override fun onAppWidgetOptionsChanged(context: Context, manager: AppWidgetManager, id: Int, options: Bundle) {
        render(context, manager, id)
        manager.notifyAppWidgetViewDataChanged(id, R.id.pages)
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == ACTION_SHOW) {
            val id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID)
            if (id != AppWidgetManager.INVALID_APPWIDGET_ID) {
                pages(context).edit().putInt("page.$id", intent.getIntExtra(EXTRA_PAGE, 0)).apply()
                render(context, AppWidgetManager.getInstance(context), id)
            }
            return
        }
        super.onReceive(context, intent)
    }

    override fun onDeleted(context: Context, ids: IntArray) {
        pages(context).edit().apply { for (id in ids) remove("page.$id") }.apply()
    }

    companion object {
        const val ACTION_SHOW = "vn.inviv.pyggsync.widget.SHOW"
        const val EXTRA_PAGE = "page"
        const val SNAPSHOT_KEY = "pygg_widget_snapshot"

        /** Which card each widget last asked for (0 Tasks, 1 Usage). */
        private fun pages(context: Context) = context.getSharedPreferences("pygg_widget_pages", Context.MODE_PRIVATE)

        fun snapshot(context: Context) = WidgetModel.parse(HomeWidgetPlugin.getData(context).getString(SNAPSHOT_KEY, null))

        /** Width and height in dp as the launcher lays the widget out now. */
        private fun size(context: Context, manager: AppWidgetManager, id: Int): Pair<Int, Int> {
            val o = manager.getAppWidgetOptions(id)
            // Launchers report portrait as min width x max height, landscape the other way round.
            val portrait = context.resources.configuration.orientation == Configuration.ORIENTATION_PORTRAIT
            val w = o.getInt(if (portrait) AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH else AppWidgetManager.OPTION_APPWIDGET_MAX_WIDTH, 0)
            val h = o.getInt(if (portrait) AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT else AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 0)
            return (if (w > 0) w else 250) to (if (h > 0) h else 110)
        }

        private fun showIntent(context: Context, id: Int, page: Int) = PendingIntent.getBroadcast(
            context, id * 2 + page,
            Intent(context, PyggWidgetProvider::class.java).setAction(ACTION_SHOW)
                .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id).putExtra(EXTRA_PAGE, page),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        private fun refreshIntent(context: Context) =
            HomeWidgetBackgroundIntent.getBroadcast(context, Uri.parse("pyggsync://widget/refresh"))

        private fun openIntent(context: Context, link: String) =
            HomeWidgetLaunchIntent.getActivity(context, MainActivity::class.java, Uri.parse("pyggsync://widget$link"))

        fun render(context: Context, manager: AppWidgetManager, id: Int) {
            val (w, h) = size(context, manager, id)
            val page = pages(context).getInt("page.$id", 0)
            // The StackView's offsets leave half of a 2x2 empty: small sizes get one full card.
            val views = if (w < 200 || h < 160) compact(context, id, page) else stack(context, id, page, w)
            manager.updateAppWidget(id, views)
        }

        private fun compact(context: Context, id: Int, page: Int): RemoteViews {
            val card = WidgetModel.pages(snapshot(context), System.currentTimeMillis())[page.coerceIn(0, 1)]
            val v = RemoteViews(context.packageName, R.layout.widget_compact)
            v.setTextViewText(R.id.c_title, card.title)
            v.setTextViewText(R.id.c_headline, card.compactHeadline)
            v.setTextColor(R.id.c_headline, context.getColor(when (card.headlineTone) {
                Tone.INK -> R.color.widget_ink
                Tone.MUTED -> R.color.widget_muted
                Tone.RUNNING -> R.color.widget_running
                Tone.WAITING -> R.color.widget_waiting
                Tone.FAILED -> R.color.widget_failed
            }))
            v.setTextViewText(R.id.c_sub, card.compactSub)
            v.setViewVisibility(R.id.c_sub, if (card.compactSub.isEmpty()) View.GONE else View.VISIBLE)
            v.setOnClickPendingIntent(R.id.compact_root, openIntent(context, card.link))
            v.setOnClickPendingIntent(R.id.c_refresh, refreshIntent(context))
            // One toggle showing where it goes: the gauge on Tasks, the checklist on Usage.
            val other = 1 - page.coerceIn(0, 1)
            v.setImageViewResource(R.id.c_toggle, if (other == 1) R.drawable.widget_ic_usage else R.drawable.widget_ic_tasks)
            v.setContentDescription(R.id.c_toggle, context.getString(if (other == 1) R.string.widget_show_usage else R.string.widget_show_tasks))
            v.setOnClickPendingIntent(R.id.c_toggle, showIntent(context, id, other))
            return v
        }

        private fun stack(context: Context, id: Int, page: Int, width: Int): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.widget_pygg)
            views.setRemoteAdapter(R.id.pages, Intent(context, PyggWidgetService::class.java).apply {
                putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id)
                // Unique per widget, so each gets its own factory (and height).
                data = Uri.parse(toUri(Intent.URI_INTENT_SCHEME))
            })
            views.setEmptyView(R.id.pages, R.id.pages_empty)
            // Three 48 dp buttons leave room for the age only on wide widgets;
            // smaller ones still say "unknown" once the data is old.
            views.setTextViewText(R.id.age, if (width >= 280) WidgetModel.ageText(snapshot(context), System.currentTimeMillis(), short = width < 330) else "")

            // Taps on a card open the app at that page's route (fill-in data
            // from the factory). A fill-in needs a mutable template.
            val launch = Intent(context, MainActivity::class.java).setAction(HomeWidgetLaunchIntent.HOME_WIDGET_LAUNCH_ACTION)
            val mutable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
            views.setPendingIntentTemplate(R.id.pages, PendingIntent.getActivity(context, 1, launch, PendingIntent.FLAG_UPDATE_CURRENT or mutable))
            views.setOnClickPendingIntent(R.id.pages_empty, openIntent(context, "/"))
            views.setOnClickPendingIntent(R.id.age, openIntent(context, "/"))
            views.setOnClickPendingIntent(R.id.refresh, refreshIntent(context))
            // Explicit targets (not "next"): still right after the user swiped.
            views.setOnClickPendingIntent(R.id.show_tasks, showIntent(context, id, 0))
            views.setOnClickPendingIntent(R.id.show_usage, showIntent(context, id, 1))
            views.setDisplayedChild(R.id.pages, page)
            return views
        }
    }
}
