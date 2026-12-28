package com.vortx.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull

/** Check the actual log representation, including types that inherit Any.toString(). */
internal fun assertDiagnosticOmits(value: Any?, vararg privateFragments: String) {
    assertNotNull(value)
    val rendered = value.toString()
    for (fragment in privateFragments) {
        assertFalse("Unexpected private text in diagnostic", rendered.contains(fragment))
    }
}
