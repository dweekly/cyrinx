package com.dweekly.cyrinx.chat.app.ui

import android.content.ActivityNotFoundException
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.provider.ContactsContract
import android.widget.Toast
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Person
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.dweekly.cyrinx.chat.ChatContact
import com.dweekly.cyrinx.chat.ChatTestTags
import com.dweekly.cyrinx.chat.app.ChatContactDraft
import com.dweekly.cyrinx.chat.app.labeledLines

/**
 * A contact card in the message list. Every value is plain text: nothing here dials, opens a link or
 * saves by itself, because the sender is unauthenticated. "Add to contacts" on a received card opens
 * the phone's own new-contact screen, filled in, where the person decides.
 */
@Composable
internal fun ContactCard(shown: ChatContact, isIncoming: Boolean, color: Color, onOpeningContacts: () -> Unit) {
    val context = LocalContext.current
    Column(modifier = Modifier.testTag(ChatTestTags.CONTACT_CARD)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Filled.Person, contentDescription = null, tint = color, modifier = Modifier.size(20.dp))
            Text(shown.name, color = color, style = MaterialTheme.typography.titleMedium, modifier = Modifier.padding(start = 6.dp))
        }
        for ((label, value) in shown.labeledLines()) {
            Text(label, color = color, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(top = 4.dp))
            Text(value, color = color, style = MaterialTheme.typography.bodyMedium)
        }
        if (isIncoming) {
            TextButton(
                onClick = { if (context.openNewContactScreen(shown)) onOpeningContacts() },
                modifier = Modifier.testTag(ChatTestTags.CONTACT_SAVE_BUTTON),
            ) { Text("Add to contacts") }
        }
    }
}

/** Needs no permission: the contacts app does the saving, after the person confirms. False when the
 * device has none. */
private fun Context.openNewContactScreen(shown: ChatContact): Boolean {
    val intent =
        Intent(ContactsContract.Intents.Insert.ACTION).setType(ContactsContract.RawContacts.CONTENT_TYPE).apply {
            putExtra(ContactsContract.Intents.Insert.NAME, shown.name)
            PHONE_EXTRAS.zip(shown.phones).forEach { (key, value) -> putExtra(key, value) }
            EMAIL_EXTRAS.zip(shown.emails).forEach { (key, value) -> putExtra(key, value) }
            shown.organization?.let { putExtra(ContactsContract.Intents.Insert.COMPANY, it) }
            shown.note?.let { putExtra(ContactsContract.Intents.Insert.NOTES, it) }
            val websites =
                shown.webAddresses.map { address ->
                    ContentValues().apply {
                        put(ContactsContract.Data.MIMETYPE, ContactsContract.CommonDataKinds.Website.CONTENT_ITEM_TYPE)
                        put(ContactsContract.CommonDataKinds.Website.URL, address)
                    }
                }
            putParcelableArrayListExtra(ContactsContract.Intents.Insert.DATA, ArrayList(websites))
        }
    return try {
        startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        Toast.makeText(this, "No contacts app on this device", Toast.LENGTH_SHORT).show()
        false
    }
}

private val PHONE_EXTRAS =
    listOf(
        ContactsContract.Intents.Insert.PHONE,
        ContactsContract.Intents.Insert.SECONDARY_PHONE,
        ContactsContract.Intents.Insert.TERTIARY_PHONE,
    )
private val EMAIL_EXTRAS =
    listOf(
        ContactsContract.Intents.Insert.EMAIL,
        ContactsContract.Intents.Insert.SECONDARY_EMAIL,
        ContactsContract.Intents.Insert.TERTIARY_EMAIL,
    )

/** "Your contact card": sent, and remembered for next time, when the person taps Send. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ContactFormSheet(canSend: Boolean, onSend: (ChatContact) -> Unit, onDismiss: () -> Unit) {
    val context = LocalContext.current
    // Saveable: turning the phone must not bring back the card as last sent.
    var draft by rememberSaveable(stateSaver = DraftSaver) { mutableStateOf(context.loadContactDraft()) }

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(modifier = Modifier.padding(horizontal = 24.dp).verticalScroll(rememberScrollState()).imePadding()) {
            Text("Your contact card", style = MaterialTheme.typography.titleLarge)
            CardField("Name", draft.name, Modifier.testTag(ChatTestTags.CONTACT_NAME_FIELD)) { draft = draft.copy(name = it) }
            CardField("Phone", draft.phone, type = KeyboardType.Phone) { draft = draft.copy(phone = it) }
            CardField("Email", draft.email, type = KeyboardType.Email) { draft = draft.copy(email = it) }
            CardField("Organization", draft.organization) { draft = draft.copy(organization = it) }
            CardField("Web address", draft.webAddress, type = KeyboardType.Uri) { draft = draft.copy(webAddress = it) }
            CardField("Note", draft.note) { draft = draft.copy(note = it) }
            Text(
                text =
                    if (draft.isTooLong) {
                        "This card is too long to send. Shorten a line."
                    } else {
                        "The card is sent as sound without encryption: any device in earshot can receive it. " +
                            "Leave out anything you would not say aloud. This app remembers the card after you send it."
                    },
                style = MaterialTheme.typography.bodySmall,
                color = if (draft.isTooLong) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(top = 12.dp),
            )
            Row(modifier = Modifier.align(Alignment.End).padding(vertical = 16.dp)) {
                TextButton(onClick = onDismiss) { Text("Cancel") }
                Button(
                    onClick = {
                        context.saveContactDraft(draft)
                        draft.contact?.let(onSend)
                        onDismiss()
                    },
                    enabled = canSend && draft.contact != null,
                    modifier = Modifier.padding(start = 8.dp).testTag(ChatTestTags.CONTACT_SEND_BUTTON),
                ) { Text("Send") }
            }
        }
    }
}

@Composable
private fun CardField(
    label: String,
    value: String,
    modifier: Modifier = Modifier,
    type: KeyboardType = KeyboardType.Text,
    onChange: (String) -> Unit,
) {
    OutlinedTextField(
        value = value,
        onValueChange = onChange,
        label = { Text(label) },
        singleLine = true,
        keyboardOptions = KeyboardOptions(keyboardType = type),
        modifier = modifier.fillMaxWidth().padding(top = 8.dp),
    )
}

private val DraftSaver =
    listSaver<ChatContactDraft, String>(
        save = { listOf(it.name, it.phone, it.email, it.organization, it.webAddress, it.note) },
        restore = { ChatContactDraft(it[0], it[1], it[2], it[3], it[4], it[5]) },
    )

private fun Context.cardStore() = getSharedPreferences("contact-card", Context.MODE_PRIVATE)

private fun Context.loadContactDraft(): ChatContactDraft {
    val store = cardStore()
    fun read(key: String) = store.getString(key, null).orEmpty()
    return ChatContactDraft(read("name"), read("phone"), read("email"), read("organization"), read("webAddress"), read("note"))
}

private fun Context.saveContactDraft(draft: ChatContactDraft) {
    cardStore().edit()
        .putString("name", draft.name)
        .putString("phone", draft.phone)
        .putString("email", draft.email)
        .putString("organization", draft.organization)
        .putString("webAddress", draft.webAddress)
        .putString("note", draft.note)
        .apply()
}
