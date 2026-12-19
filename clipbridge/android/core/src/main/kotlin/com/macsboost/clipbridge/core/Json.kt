// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

/** A small JSON reader and writer, so the core needs nothing beyond the Kotlin and Java standard libraries.
 *  Objects are LinkedHashMap<String, Any?>, arrays ArrayList<Any?>, whole numbers Long, others Double. */
typealias JObj = Map<String, Any?>

object Json {
    private const val MAX_DEPTH = 64

    fun parse(s: String): Any? {
        val p = Parser(s)
        p.ws()
        val v = p.value(0)
        p.ws()
        if (p.i != s.length) throw IllegalArgumentException("JSON: text after the value")
        return v
    }

    @Suppress("UNCHECKED_CAST")
    fun obj(s: String): MutableMap<String, Any?> =
        parse(s) as? MutableMap<String, Any?> ?: throw IllegalArgumentException("JSON: not an object")

    fun write(v: Any?): String = StringBuilder().also { put(it, v) }.toString()

    private fun put(sb: StringBuilder, v: Any?) {
        when (v) {
            null -> sb.append("null")
            is Boolean -> sb.append(if (v) "true" else "false")
            is Int, is Long, is Short, is Byte -> sb.append(v.toString())
            is Number -> {
                val d = v.toDouble()
                if (d.isNaN() || d.isInfinite()) sb.append("null")
                else if (d == Math.rint(d) && Math.abs(d) < 1e15) sb.append(d.toLong().toString())
                else sb.append(d.toString())
            }
            is String -> str(sb, v)
            is Map<*, *> -> {
                sb.append('{')
                var first = true
                for ((k, x) in v) {
                    if (!first) sb.append(',')
                    first = false
                    str(sb, k.toString())
                    sb.append(':')
                    put(sb, x)
                }
                sb.append('}')
            }
            is Iterable<*> -> {
                sb.append('[')
                var first = true
                for (x in v) {
                    if (!first) sb.append(',')
                    first = false
                    put(sb, x)
                }
                sb.append(']')
            }
            else -> str(sb, v.toString())
        }
    }

    private fun str(sb: StringBuilder, s: String) {
        sb.append('"')
        for (c in s) {
            when {
                c == '"' -> sb.append("\\\"")
                c == '\\' -> sb.append("\\\\")
                c == '\n' -> sb.append("\\n")
                c == '\r' -> sb.append("\\r")
                c == '\t' -> sb.append("\\t")
                c < ' ' || c == '\u007f' || c == '\u2028' || c == '\u2029' ->
                    sb.append("\\u").append(String.format("%04x", c.code))
                else -> sb.append(c)
            }
        }
        sb.append('"')
    }

    private class Parser(val s: String) {
        var i = 0

        fun ws() {
            while (i < s.length && (s[i] == ' ' || s[i] == '\n' || s[i] == '\r' || s[i] == '\t')) i++
        }

        fun fail(what: String): Nothing = throw IllegalArgumentException("JSON: $what at $i")

        fun value(depth: Int): Any? {
            if (depth > MAX_DEPTH) fail("too deep")
            if (i >= s.length) fail("unexpected end")
            return when (val c = s[i]) {
                '{' -> {
                    i++
                    val m = LinkedHashMap<String, Any?>()
                    ws()
                    if (i < s.length && s[i] == '}') { i++; return m }
                    while (true) {
                        ws()
                        if (i >= s.length || s[i] != '"') fail("expected a name")
                        val k = string()
                        ws()
                        if (i >= s.length || s[i] != ':') fail("expected ':'")
                        i++
                        ws()
                        m[k] = value(depth + 1)
                        ws()
                        if (i >= s.length) fail("unexpected end")
                        if (s[i] == ',') { i++; continue }
                        if (s[i] == '}') { i++; return m }
                        fail("expected ',' or '}'")
                    }
                    @Suppress("UNREACHABLE_CODE") m
                }
                '[' -> {
                    i++
                    val a = ArrayList<Any?>()
                    ws()
                    if (i < s.length && s[i] == ']') { i++; return a }
                    while (true) {
                        ws()
                        a.add(value(depth + 1))
                        ws()
                        if (i >= s.length) fail("unexpected end")
                        if (s[i] == ',') { i++; continue }
                        if (s[i] == ']') { i++; return a }
                        fail("expected ',' or ']'")
                    }
                    @Suppress("UNREACHABLE_CODE") a
                }
                '"' -> string()
                't' -> word("true", true)
                'f' -> word("false", false)
                'n' -> word("null", null)
                else -> if (c == '-' || c in '0'..'9') number() else fail("unexpected '$c'")
            }
        }

        fun word(w: String, v: Any?): Any? {
            if (!s.startsWith(w, i)) fail("unexpected text")
            i += w.length
            return v
        }

        fun number(): Any {
            val a = i
            if (s[i] == '-') i++
            while (i < s.length && s[i] in '0'..'9') i++
            var whole = true
            if (i < s.length && s[i] == '.') { whole = false; i++; while (i < s.length && s[i] in '0'..'9') i++ }
            if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
                whole = false; i++
                if (i < s.length && (s[i] == '+' || s[i] == '-')) i++
                while (i < s.length && s[i] in '0'..'9') i++
            }
            val t = s.substring(a, i)
            if (whole) t.toLongOrNull()?.let { return it }
            return t.toDoubleOrNull() ?: fail("bad number")
        }

        fun string(): String {
            i++
            val sb = StringBuilder()
            while (true) {
                if (i >= s.length) fail("unterminated string")
                val c = s[i++]
                when (c) {
                    '"' -> return sb.toString()
                    '\\' -> {
                        if (i >= s.length) fail("unterminated string")
                        when (val e = s[i++]) {
                            '"' -> sb.append('"'); '\\' -> sb.append('\\'); '/' -> sb.append('/')
                            'b' -> sb.append('\b'); 'f' -> sb.append('\u000c'); 'n' -> sb.append('\n')
                            'r' -> sb.append('\r'); 't' -> sb.append('\t')
                            'u' -> {
                                if (i + 4 > s.length) fail("bad \\u")
                                sb.append((s.substring(i, i + 4).toIntOrNull(16) ?: fail("bad \\u")).toChar())
                                i += 4
                            }
                            else -> fail("bad escape '$e'")
                        }
                    }
                    else -> sb.append(c)
                }
            }
        }
    }
}

// Lenient readers, as the reference's `m.get(...)` with int() and str().
fun JObj.str(k: String, d: String = ""): String = when (val v = this[k]) { null -> d; is String -> v; else -> v.toString() }
fun JObj.strOrNull(k: String): String? = this[k] as? String
fun JObj.long(k: String, d: Long = 0): Long = when (val v = this[k]) {
    is Number -> v.toLong(); is String -> v.toLongOrNull() ?: d; is Boolean -> if (v) 1 else 0; else -> d
}
fun JObj.int(k: String, d: Int = 0): Int = long(k, d.toLong()).coerceIn(Int.MIN_VALUE.toLong(), Int.MAX_VALUE.toLong()).toInt()
fun JObj.bool(k: String, d: Boolean = false): Boolean = this[k] as? Boolean ?: d
@Suppress("UNCHECKED_CAST")
fun JObj.obj(k: String): MutableMap<String, Any?>? = this[k] as? MutableMap<String, Any?>
@Suppress("UNCHECKED_CAST")
fun JObj.list(k: String): List<Any?> = this[k] as? List<Any?> ?: emptyList()
