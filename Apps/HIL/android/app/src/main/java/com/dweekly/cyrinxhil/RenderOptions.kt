package com.dweekly.cyrinxhil

import android.content.Intent
import com.dweekly.cyrinx.audio.RenderRequest

/**
 * The speaker request for `link` and `stream_tx`. The library's defaults apply unless the
 * command overrides them for a measurement: `queue_multiple` and `queue_max_multiple` in units
 * of the platform's minimum buffer, and `performance_mode` (0 none, 1 low latency, 2 power
 * saving).
 */
internal fun renderRequest(intent: Intent, sampleRate: Int): RenderRequest {
    val default = RenderRequest(sampleRate)
    val multiple = intent.getIntExtra("queue_multiple", default.bufferMultiple)
    return default.copy(
        bufferMultiple = multiple,
        maxBufferMultiple = intent.getIntExtra("queue_max_multiple", maxOf(multiple, default.maxBufferMultiple)),
        performanceMode = intent.getIntExtra("performance_mode", default.performanceMode),
    )
}
