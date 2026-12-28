package com.vortx.android.ui

import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.activity.result.contract.ActivityResultContracts

// Some Android TV images resolve every document intent to a placeholder that immediately
// finishes. Only the actual resolved activity determines whether the picker can open.
internal fun ComponentName?.isDocumentPicker(): Boolean = this != null &&
    !(packageName == "com.android.tv.frameworkpackagestubs" &&
        className == "com.android.tv.frameworkpackagestubs.Stubs\$DocumentsStub")

internal fun Intent.requireDocumentPicker(context: Context): Intent = apply {
    if (!resolveActivity(context.packageManager).isDocumentPicker()) throw ActivityNotFoundException()
}

// Registration keeps working after rotation even if a provider disappears while a
// result is pending. Check the original intent at launch, before Android opens it.
internal class CheckedOpenDocument : ActivityResultContracts.OpenDocument() {
    override fun createIntent(context: Context, input: Array<String>): Intent =
        super.createIntent(context, input).requireDocumentPicker(context)
}

internal class CheckedOpenDocumentTree : ActivityResultContracts.OpenDocumentTree() {
    override fun createIntent(context: Context, input: Uri?): Intent =
        super.createIntent(context, input).requireDocumentPicker(context)
}

internal class CheckedCreateDocument(mimeType: String) : ActivityResultContracts.CreateDocument(mimeType) {
    override fun createIntent(context: Context, input: String): Intent =
        super.createIntent(context, input).requireDocumentPicker(context)
}
