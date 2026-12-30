// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

/** December 2026: the words that go with the paperclip's states, the same on every system. */
object Words {
    /** The first line when the last copy didn't go across: the reason, and what to do. */
    fun notDelivered(nd: Engine.NotDelivered?): String {
        if (nd == null || nd.peers.isEmpty()) return ""
        if (nd.direction == "in") return "A copy from ${nd.peers[0].name} broke off before it arrived. Copy it again there."
        val size = Engine.human(nd.size)
        val out = ArrayList<String>()
        val order = nd.peers.map { it.why }.distinct()
        for (w in order.take(2)) {
            val who = nd.peers.filter { it.why == w }.map { it.name }
            val many = who.size > 1
            val tail = when (w) {
                "too big for bluetooth" -> "$size is too big for Bluetooth. Put both on the same network."
                "needs the network" -> "files this size need the network. Put both on the same network."
                "over the limit" -> "$size is over the copy limit. Raise it in ClipBridge's settings."
                "failed" -> "the transfer broke off. Copy it again."
                "gone" -> if (many) "they aren't connected now. They get the copy if they are back within 2 minutes."
                          else "it isn't connected now. It gets the copy if it is back within 2 minutes."
                else -> "$w."
            }
            out.add("Didn't reach ${who.joinToString(", ")}: $tail")
        }
        if (order.size > 2) out.add("and ${order.size - 2} more")
        return out.joinToString(" ")
    }

    /** December 2026: "Copied 6 min ago on Office PC", for a copy older than 2 minutes that can be fetched with Get. */
    fun older(name: String, ageSeconds: Double): String = "Copied ${Math.max(1L, Math.floor(ageSeconds / 60.0).toLong())} min ago on $name"

    /** "On · 2 of 3 linked · Shop PC away": how many machines are linked, and who is missing. */
    fun linked(names: List<String>, up: List<Boolean>): String {
        if (names.isEmpty()) return "On"
        val n = up.count { it }
        val away = names.filterIndexed { i, _ -> !up[i] }
        var s = "On \u00b7 $n of ${names.size} linked"
        if (away.isNotEmpty() && n > 0) s += " \u00b7 " + (if (away.size <= 2) away.joinToString(" and ") else "${away[0]} and ${away.size - 1} more") + " away"
        return s
    }
}
