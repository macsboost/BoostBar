// ClipBridge for Android. Copyright 2026 Mac McAlpine and macsboost incorporated (https://macsboost.com).
// PolyForm Noncommercial License 1.0.0; see ../NOTICE.md.
package com.macsboost.clipbridge.core

import java.io.File

/** Where the member's state is kept. On Android the text is sealed with a key held in the Android Keystore before it
 *  touches the disk (see the app's KeystoreStorage); the plain file version is for tests on a computer. */
interface Storage {
    fun load(): String?
    fun save(text: String)
}

class FileStorage(private val file: File) : Storage {
    override fun load(): String? = if (file.exists()) file.readText() else null
    override fun save(text: String) {
        file.parentFile?.mkdirs()
        val tmp = File(file.path + ".tmp")
        tmp.writeText(text)
        if (!tmp.renameTo(file)) { file.delete(); tmp.renameTo(file) }
    }
}

/** What a member keeps: its two keys, the group, and a few settings. */
class Store(private val storage: Storage, name: String, platform: String) {
    private val lock = Any()
    val d: MutableMap<String, Any?> = try { storage.load()?.let { Json.obj(it) } } catch (e: Exception) { null } ?: LinkedHashMap()
    val sign: C.Key
    val agree: C.Key

    init {
        if (d["sign"] !is String || d["agree"] !is String) {
            val s = C.Key.generate()
            val a = C.Key.generate()
            d["sign"] = C.b64(s.raw); d["sign_pub"] = C.b64(s.pub)
            d["agree"] = C.b64(a.raw); d["agree_pub"] = C.b64(a.pub)
            d["added"] = System.currentTimeMillis()
        }
        if (d["name"] !is String) d["name"] = name
        if (d["platform"] !is String) d["platform"] = platform
        if (d["enabled"] !is Boolean) d["enabled"] = true
        if (d["paused"] !is Boolean) d["paused"] = false
        if (!d.containsKey("group")) d["group"] = null
        sign = C.Key.of(C.unb64(d.str("sign")), d.strOrNull("sign_pub")?.let { C.unb64(it) })
        agree = C.Key.of(C.unb64(d.str("agree")), d.strOrNull("agree_pub")?.let { C.unb64(it) })
        save()
    }

    val me: Map<String, Any?>
        get() = linkedMapOf("id" to C.memberId(sign.pub, agree.pub), "sign_pub" to C.b64(sign.pub),
            "agree_pub" to C.b64(agree.pub), "name" to d.str("name"), "platform" to d.str("platform"),
            "added" to d.long("added"))

    fun save() = synchronized(lock) { storage.save(Json.write(d)) }
    fun get(k: String): Any? = synchronized(lock) { d[k] }
    fun set(k: String, v: Any?) = synchronized(lock) { d[k] = v; storage.save(Json.write(d)) }
}
