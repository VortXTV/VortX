package com.vortx.android.player

import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/** One primary load. With the panel closed, reads pass straight through with no listener or byte history. */
@UnstableApi
internal class MeterInput {
    private val demand = AtomicReference<AtomicLong?>()

    fun start() = AtomicLong().also(demand::set)
    fun current(counter: AtomicLong) = demand.get() === counter
    fun stop(counter: AtomicLong) { demand.compareAndSet(counter, null) }

    fun metered(delegate: DataSource.Factory) = DataSource.Factory {
        val source = delegate.createDataSource()
        object : DataSource by source {
            // The Java default would silently supply an empty map and erase response range evidence.
            override fun getResponseHeaders(): Map<String, List<String>> = source.responseHeaders

            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                val counter = demand.get() ?: return source.read(buffer, offset, length)
                val read = source.read(buffer, offset, length)
                if (read > 0 && current(counter)) counter.addAndGet(read.toLong())
                return read
            }
        }
    }
}
