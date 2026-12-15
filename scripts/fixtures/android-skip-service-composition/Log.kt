package android.util

/** Capture only the synthetic messages from the service under test. */
object Log {
    val messages = mutableListOf<String>()
    @JvmStatic fun i(tag: String, message: String): Int {
        messages += message
        return 0
    }
}
