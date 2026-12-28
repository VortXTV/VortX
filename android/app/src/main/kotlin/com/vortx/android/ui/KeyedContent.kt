package com.vortx.android.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.key

/**
 * Keep early returns local to a real composable lambda. This compiler can leave
 * an invalid non-local return in bytecode for a labelled return inside inline
 * key. Compare all identity parts by value so ordinary recomposition retains state.
 */
@Composable
internal fun <T> keyedContent(vararg keys: Any?, content: @Composable () -> T): T =
    key(keys.asList()) { content() }
