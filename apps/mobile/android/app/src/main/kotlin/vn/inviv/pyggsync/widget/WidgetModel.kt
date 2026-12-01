package vn.inviv.pyggsync.widget

import org.json.JSONArray
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

/** Colour role of a text or bar, mapped to the app's palette by the renderer. */
enum class Tone { INK, MUTED, RUNNING, WAITING, FAILED }

data class Row(val title: String, val value: String, val valueTone: Tone, val detail: String)

/** Usage bar: percent filled (capped at 100) and its colour. */
data class Bar(val percent: Int, val tone: Tone)

/** What one page of the widget shows. [link] is the app route a tap opens. */
data class Page(
    val title: String,
    val headline: String,
    val headlineTone: Tone,
    val sub: String,
    val bar: Bar?,
    val rows: List<Row>,
    /** Items beyond [rows] that the snapshot left out. */
    val extra: Int,
    val link: String,
    /** Three-line 2x2 version: headline and one line of context. */
    val compactHeadline: String = headline,
    val compactSub: String = sub,
)

/**
 * Turns the snapshot the app writes (lib/core/home_widget_sync.dart) into the
 * two pages. Honest about age: a snapshot older than [STALE_MS] no longer
 * says what is running, and a usage reading older than that shows as
 * unknown, never as a number (as in the app: "Old readings show as unknown").
 */
object WidgetModel {
    const val STALE_MS = 15 * 60 * 1000L
    private const val SKEW_MS = 30 * 1000L

    fun parse(raw: String?): JSONObject? = try {
        raw?.let { JSONObject(it) }?.takeIf { it.optInt("v") == 1 }
    } catch (_: Exception) {
        null
    }

    fun ageText(snapshot: JSONObject?, now: Long, short: Boolean = false): String {
        val at = snapshot?.optLong("at", 0L) ?: 0L
        if (at <= 0L) return if (short) "" else "Open the app to load"
        return if (short) ago(at, now) else "Updated " + ago(at, now)
    }

    fun ago(at: Long, now: Long): String {
        val d = now - at
        return when {
            d < 60_000L -> "just now"
            d < 3_600_000L -> "${d / 60_000L}m ago"
            d < 86_400_000L -> "${d / 3_600_000L}h ago"
            else -> SimpleDateFormat("d MMM, HH:mm", Locale.getDefault()).format(Date(at))
        }
    }

    fun pages(s: JSONObject?, now: Long): List<Page> = listOf(tasks(s, now), usage(s, now))

    private fun notReady(s: JSONObject?, title: String, link: String): Page? = when (s?.optString("state")) {
        null, "" -> Page(title, "Open Pygg Sync", Tone.INK, "The widget fills in once the app has loaded.", null, emptyList(), 0, "/", "Open app", "To load")
        "not_paired" -> Page(title, "Not paired", Tone.INK, "Pair this phone with a PC in the app.", null, emptyList(), 0, "/settings", "Not paired", "Pair in the app")
        "error" -> Page(title, "Relay unreachable", Tone.MUTED, "Check the connection in the app.", null, emptyList(), 0, link, "Offline", "Relay unreachable")
        "ok" -> null
        else -> Page(title, "Loading", Tone.MUTED, "", null, emptyList(), 0, link)
    }

    private val statusLabel = mapOf(
        "running" to "Running", "waiting_approval" to "Needs approval", "waiting_input" to "Needs input",
        "rate_limited" to "Rate limited", "failed" to "Failed", "interrupted" to "Interrupted",
    )

    private fun statusTone(status: String) = when (status) {
        "running" -> Tone.RUNNING
        "waiting_approval", "waiting_input", "rate_limited" -> Tone.WAITING
        "failed" -> Tone.FAILED
        else -> Tone.MUTED
    }

    fun tasks(s: JSONObject?, now: Long): Page {
        notReady(s, "Tasks", "/sessions")?.let { return it }
        s!!
        val stale = now - s.optLong("at") > STALE_MS
        val list = s.optJSONArray("tasks") ?: JSONArray()
        val running = s.optInt("running")
        val waiting = s.optInt("waiting")
        val pcs = s.optInt("pcs")
        val online = s.optInt("online")
        val locked = s.optInt("locked")
        val rows = (0 until list.length()).mapNotNull { list.optJSONObject(it) }.map { t ->
            val status = t.optString("status")
            val activity = t.optString("activity").takeIf { it.isNotEmpty() && it != "null" }
            val detail = listOfNotNull(t.optString("agentLabel"), activity?.let { "Using $it" } ?: t.optString("pc").takeIf { pcs > 1 })
                .filter { it.isNotEmpty() }.joinToString(" · ")
            Row(t.optString("title"), statusLabel[status] ?: status, if (stale) Tone.MUTED else statusTone(status), detail)
        }
        val (headline, tone) = when {
            stale -> "Status unknown" to Tone.MUTED
            waiting > 0 -> "$waiting need${if (waiting == 1) "s" else ""} you" to Tone.WAITING
            running > 0 -> "$running running" to Tone.RUNNING
            pcs == 0 -> "No PC yet" to Tone.INK
            locked > 0 && rows.isEmpty() -> "Locked" to Tone.MUTED
            rows.isNotEmpty() -> "Nothing running" to Tone.INK
            else -> "No active tasks" to Tone.INK
        }
        val sub = when {
            stale -> "Last seen: " + when {
                waiting > 0 -> "$waiting needed you"
                running > 0 -> "$running running"
                else -> "nothing running"
            }
            pcs == 0 -> "Install Pygg Sync on a PC."
            locked > 0 && rows.isEmpty() -> "Verify this phone in the app to see tasks."
            online < pcs -> if (online == 0) "${if (pcs == 1) "PC" else "Every PC"} offline" else "${pcs - online} of $pcs PCs offline"
            else -> rows.firstOrNull()?.let { "${it.title} · ${it.value}" } ?: "On ${if (pcs == 1) "1 PC" else "$pcs PCs"}"
        }
        val total = s.optInt("total", rows.size)
        val compactHeadline = when {
            stale -> "Unknown"
            waiting > 0 -> "$waiting waiting"
            running > 0 -> "$running running"
            pcs == 0 -> "No PC"
            locked > 0 && rows.isEmpty() -> "Locked"
            else -> "No tasks"
        }
        val compactSub = when {
            stale || pcs == 0 || (locked > 0 && rows.isEmpty()) -> sub
            online < pcs -> sub
            else -> rows.firstOrNull()?.title ?: ""
        }
        return Page("Tasks", headline, tone, sub, null, rows, (total - rows.size).coerceAtLeast(0), "/sessions", compactHeadline, compactSub)
    }

    private data class Reading(val provider: String, val window: String, val used: Int, val resetsAt: Long, val observedAt: Long, val fresh: Boolean)

    private fun usedTone(used: Int) = when {
        used >= 90 -> Tone.FAILED
        used >= 70 -> Tone.WAITING
        else -> Tone.INK
    }

    /**
     * The headline is the main provider's fullest current window. The main
     * provider is the first in the snapshot (Claude Code, then Codex, then
     * the rest, as on the Usage page), so a fresh Cursor reading never
     * stands in for a stale Claude Code one.
     */
    fun usage(s: JSONObject?, now: Long): Page {
        notReady(s, "Usage", "/usage")?.let { return it }
        s!!
        val providers = s.optJSONArray("usage") ?: JSONArray()
        val byProvider = (0 until providers.length()).mapNotNull { providers.optJSONObject(it) }.map { p ->
            val observed = p.optLong("observedAt")
            val age = now - observed
            val fresh = age >= -SKEW_MS && age < STALE_MS
            val windows = p.optJSONArray("windows") ?: JSONArray()
            (0 until windows.length()).mapNotNull { windows.optJSONObject(it) }.map { w ->
                Reading(p.optString("label"), w.optString("label"), w.optInt("used"), w.optLong("resetsAt", 0L), observed, fresh)
            }.sortedWith(compareByDescending<Reading> { it.used }.thenBy { if (it.resetsAt > 0) it.resetsAt else Long.MAX_VALUE })
        }.filter { it.isNotEmpty() }
        val primary = byProvider.firstOrNull()
            ?: return Page("Usage", "No usage yet", Tone.INK, "Use Claude Code or Codex on a PC.", null, emptyList(), 0, "/usage", "No usage", "Not reported yet")
        val top = primary.first()
        val others = primary.drop(1) + byProvider.drop(1).flatten()
        val rows = others.map { r ->
            Row("${r.provider} · ${r.window}", if (r.fresh) "${r.used}%" else "Unknown", if (r.fresh) usedTone(r.used) else Tone.MUTED,
                if (r.fresh) resetText(r.used, r.resetsAt, now) else "Reading ${ago(r.observedAt, now)}")
        }
        val id = "${top.provider} · ${top.window}"
        return if (top.fresh) {
            Page("Usage", "${top.used}%", usedTone(top.used), "$id · ${resetText(top.used, top.resetsAt, now)}",
                Bar(top.used.coerceIn(0, 100), when { top.used >= 90 -> Tone.FAILED; top.used >= 70 -> Tone.WAITING; else -> Tone.MUTED }),
                rows, 0, "/usage", "${top.used}%", id)
        } else {
            Page("Usage", "Usage unknown", Tone.MUTED, "Last ${top.used}% · $id · ${ago(top.observedAt, now)}", null, rows, 0, "/usage",
                "Unknown", "Last ${top.used}% · ${ago(top.observedAt, now)}")
        }
    }

    private fun resetText(used: Int, resetsAt: Long, now: Long): String {
        if (used > 100) return if (resetsAt > 0) "over · resets ${clock(resetsAt, now)}" else "over the limit"
        if (resetsAt <= 0) return "${100 - used}% left"
        if (resetsAt < now) return "reset time passed"
        return "resets ${clock(resetsAt, now)}"
    }

    /** `14:20` today, `Mon 09:00` within a week, `3 Dec` after. */
    private fun clock(at: Long, now: Long): String {
        val a = Calendar.getInstance().apply { timeInMillis = at }
        val n = Calendar.getInstance().apply { timeInMillis = now }
        val sameDay = a.get(Calendar.YEAR) == n.get(Calendar.YEAR) && a.get(Calendar.DAY_OF_YEAR) == n.get(Calendar.DAY_OF_YEAR)
        val pattern = when {
            sameDay -> "HH:mm"
            at - now < 6 * 86_400_000L -> "EEE HH:mm"
            else -> "d MMM"
        }
        return SimpleDateFormat(pattern, Locale.getDefault()).format(Date(at))
    }
}
