package app.airlink.airlink

/**
 * One transfer notification exactly as Dart last described it.
 *
 * Pure Kotlin with no Android types, so parsing and progress rules can be
 * unit tested on a host. Values arrive over a method channel and are treated
 * as untrusted shape-wise: strings are capped, byte counts are clamped, and
 * anything unusable becomes null instead of a crash inside a service.
 */
data class TransferNoticeState(
    val id: String,
    val title: String,
    val text: String,
    val done: Long,
    val total: Long,
    val actionLabel: String? = null,
    val channelName: String? = null
) {
    /** Unknown totals stay indeterminate; no percentage is invented. */
    val indeterminate: Boolean get() = total <= 0L

    /**
     * Progress in thousandths, fine enough that a large transfer visibly
     * moves without asking the notification to render raw byte counts.
     * Computed in Double so multi-gigabyte totals cannot overflow.
     */
    fun permille(): Int =
        if (indeterminate) 0
        else (done.toDouble() / total.toDouble() * 1000.0).toInt().coerceIn(0, 1000)

    companion object {
        fun fromMap(map: Map<*, *>?): TransferNoticeState? {
            if (map == null) return null
            val id = (map["id"] as? String)?.take(64)?.takeIf { it.isNotBlank() } ?: return null
            val title = (map["title"] as? String)?.take(120)?.takeIf { it.isNotBlank() }
                ?: return null
            val total = (map["total"] as? Number)?.toLong()?.coerceAtLeast(0L) ?: 0L
            val done = (map["done"] as? Number)?.toLong() ?: 0L
            return TransferNoticeState(
                id = id,
                title = title,
                text = (map["text"] as? String)?.take(240) ?: "",
                done = if (total <= 0L) 0L else done.coerceIn(0L, total),
                total = total,
                actionLabel = (map["actionLabel"] as? String)?.take(40)?.takeIf { it.isNotBlank() },
                channelName = (map["channelName"] as? String)?.take(80)?.takeIf { it.isNotBlank() }
            )
        }
    }
}
