package com.vortx.android.ui.tv

import androidx.activity.compose.BackHandler
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.UpcomingCalendar
import com.vortx.android.ui.viewmodel.HomeViewModel

/** Use Home's existing release coverage and the current activity's guide on both TV editions. */
@Composable
fun TvUpcomingScreen(
    viewModel: HomeViewModel,
    onItem: (MetaItem) -> Unit,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    onCalendarStation: ((LiveViewModel, MetaItem, String) -> Unit)? = null,
) {
    BackHandler(onBack = onBack)
    UpcomingCalendar(viewModel, tv = true, onItem, onCalendarStation, onBack, modifier)
}
