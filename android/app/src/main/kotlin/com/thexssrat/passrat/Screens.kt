package com.thexssrat.passrat

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.annotation.DrawableRes
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.thexssrat.passrat.core.Code
import com.thexssrat.passrat.core.Digits
import com.thexssrat.passrat.core.Item
import com.thexssrat.passrat.core.Login
import com.thexssrat.passrat.core.Mail
import com.thexssrat.passrat.core.Member
import com.thexssrat.passrat.core.Project
import com.thexssrat.passrat.core.Secret
import com.thexssrat.passrat.core.Shared
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.delay

private val amber = Color(0xFFFFBF3D); private val ink = Color(0xFF1F1F1F)
private val light = lightColorScheme(
    primary = ink, onPrimary = Color.White, secondaryContainer = amber, onSecondaryContainer = ink, background = Color.White, surface = Color.White, onSurface = ink, onBackground = ink,
    surfaceContainer = Color(0xFFF4F4F2), surfaceContainerHigh = Color(0xFFF4F4F2), surfaceVariant = Color(0xFFE8E8E4), onSurfaceVariant = Color(0xFF55554F), outline = Color(0xFF85857E),
)
private val dark = darkColorScheme(
    primary = amber, onPrimary = ink, secondaryContainer = amber, onSecondaryContainer = ink, background = Color(0xFF141414), surface = Color(0xFF141414),
    surfaceContainer = Color(0xFF222220), surfaceContainerHigh = Color(0xFF2A2A28), surfaceVariant = Color(0xFF3A3A37), onSurfaceVariant = Color(0xFFC6C6BF), outline = Color(0xFF90908A),
)

@Composable
fun Root(model: PhoneModel, activity: Activity) = MaterialTheme(if (isSystemInDarkTheme()) dark else light) {
    val state = model.state; val shared = model.shared
    when {
        !model.secure -> Message(R.drawable.phone, "Set a screen lock first", "PassRat needs a PIN, pattern or password on this phone, because that protects what is in it.") {
            Button({ activity.startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS)) }) { Text("Open Settings") }
        }
        !model.unlocked -> Message(R.drawable.key, "PassRat is locked", model.note) { Button({ model.unlock(activity) }) { Text("Unlock") } }
        model.broken -> Message(R.drawable.key, "PassRat can't open the vault", "Erase PassRat here and join again with a new serial key. Your Mac keeps everything. ${model.note}") {
            Button({ model.erase(activity) }, enabled = !model.busy) { Text("Erase From This Phone") }
        }
        state == Member.State.Joined && shared != null -> Vault(model, shared, activity)
        state is Member.State.Joining -> Waiting(model, state.number, activity)
        else -> Join(model)
    }
}

@Composable
private fun Message(@DrawableRes icon: Int, title: String, text: String, action: @Composable () -> Unit = {}) = Scaffold { inside ->
    Column(Modifier.fillMaxSize().padding(inside).padding(24.dp), Arrangement.spacedBy(16.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
        Icon(painterResource(icon), null, Modifier.size(56.dp), MaterialTheme.colorScheme.primary)
        Text(title, style = MaterialTheme.typography.headlineSmall, textAlign = TextAlign.Center)
        if (text.isNotBlank()) Text(text, textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
        action()
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Page(title: String, back: (() -> Unit)? = null, bottom: @Composable () -> Unit = {}, content: @Composable (Modifier) -> Unit) {
    if (back != null) BackHandler(onBack = back)
    Scaffold(
        topBar = { TopAppBar({ Text(title, maxLines = 1) }, navigationIcon = { if (back != null) IconButton(back) { Icon(painterResource(R.drawable.back), "Back") } }) },
        bottomBar = bottom,
    ) { content(Modifier.fillMaxSize().padding(it)) }
}

@Composable
private fun Form(modifier: Modifier, content: @Composable ColumnScope.() -> Unit) =
    Column(modifier.imePadding().verticalScroll(rememberScrollState()).padding(16.dp), Arrangement.spacedBy(12.dp), content = content)

@Composable
private fun Quiet(text: String) = Text(text, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)

@Composable
private fun Problems(model: PhoneModel) {
    for (text in listOfNotNull(model.problem, model.note.ifEmpty { null }).distinct()) Text(text, color = MaterialTheme.colorScheme.error)
}

@Composable
private fun Sure(title: String, text: String, yes: String, done: () -> Unit, act: () -> Unit) = AlertDialog(
    onDismissRequest = done, title = { Text(title) }, text = { Text(text) },
    confirmButton = { TextButton({ done(); act() }) { Text(yes, color = MaterialTheme.colorScheme.error) } }, dismissButton = { TextButton(done) { Text("Cancel") } },
)

// First use

@Composable
private fun Join(model: PhoneModel) {
    // Not saved with the screen, so the serial key isn't written anywhere.
    var serial by remember { mutableStateOf("") }
    var scanning by remember { mutableStateOf(false) }
    val context = androidx.compose.ui.platform.LocalContext.current
    if (scanning) return Page("Scan QR Code", { scanning = false }) { modifier -> Scanner(modifier) { serial = it; scanning = false; model.join(it) } }
    Page("PassRat") { modifier ->
        Form(modifier) {
            if (model.state == Member.State.CutOff) Text("This phone's access was removed on your Mac. Everything shared with it was deleted here.", fontWeight = FontWeight.Bold)
            Text("1. On your Mac, open PassRat, then Devices, and make a serial key for this phone.")
            Text("2. Choose what this phone may use.")
            Text("3. Scan the QR code your Mac shows next to the key, or paste the key below.")
            Quiet("A serial key works once. This phone gets only what you chose.")
            Button({ scanning = true }, Modifier.fillMaxWidth(), enabled = !model.busy) { Text("Scan QR Code") }
            OutlinedTextField(
                serial, { serial = it }, Modifier.fillMaxWidth(), label = { Text("Serial key") }, placeholder = { Text("PR1-…") }, minLines = 2, maxLines = 6,
                textStyle = androidx.compose.ui.text.TextStyle(fontFamily = FontFamily.Monospace, fontSize = 16.sp, color = MaterialTheme.colorScheme.onSurface),
                // Keyboards don't learn what is typed in a password box.
                keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Password),
            )
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
                OutlinedButton({ serial = context.getSystemService(ClipboardManager::class.java).primaryClip?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty() }, enabled = !model.busy) { Text("Paste") }
                Button({ model.join(serial) }, enabled = serial.isNotBlank() && !model.busy) { Text("Join") }
                if (model.busy) CircularProgressIndicator(Modifier.size(24.dp))
            }
            Problems(model)
        }
    }
}

@Composable
private fun Waiting(model: PhoneModel, number: String?, activity: Activity) {
    var stopping by remember { mutableStateOf(false) }
    Page("Almost there") { modifier ->
        Form(modifier) {
            if (number != null) {
                Text("Approve this phone on your Mac", style = MaterialTheme.typography.titleLarge)
                Text(number, fontSize = 48.sp, fontWeight = FontWeight.Bold)
                Quiet("Approve it only if your Mac shows this number.")
            } else Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(24.dp))
                Text("Waiting for your Mac. Keep PassRat open there.")
            }
            Problems(model)
            OutlinedButton({ stopping = true }, enabled = !model.busy) { Text("Stop") }
        }
    }
    if (stopping) Sure("Stop joining?", "This serial key can't be used again. You make a new one on your Mac.", "Stop", { stopping = false }) { model.erase(activity) }
}

// What is shared

private enum class Tab(val title: String, @DrawableRes val icon: Int) { Logins("Logins", R.drawable.key), Codes("Codes", R.drawable.clock), Projects("Projects", R.drawable.folder), Mailbox("Mailbox", R.drawable.mail), Phone("This phone", R.drawable.phone) }

@Composable
private fun Vault(model: PhoneModel, shared: Shared, activity: Activity) {
    var tab by remember { mutableStateOf(Tab.Logins) }
    var search by remember { mutableStateOf("") }
    var searchCodes by remember { mutableStateOf("") }
    // Ids, so an item that is taken away or replaced closes by itself.
    var item by remember { mutableStateOf<String?>(null) }
    var project by remember { mutableStateOf<String?>(null) }
    var mail by remember { mutableStateOf<String?>(null) }
    val login = shared.logins.find { it.id == item }; val secret = shared.secrets.find { it.id == item }; val code = shared.codes.find { it.id == item }; val open = shared.projects.find { it.id == project }
    val message = model.mails.find { it.id == mail }
    val close = { item = null; model.note = "" }
    val bar = @Composable {
        NavigationBar { for (one in Tab.entries) NavigationBarItem(tab == one, { tab = one; model.note = "" }, { Icon(painterResource(one.icon), null, Modifier.size(24.dp)) }, label = { Text(one.title) }) }
    }
    when {
        login != null -> Page(login.title, close) { LoginPage(it, model, shared, login, activity) }
        secret != null -> Page(secret.name, close) { modifier ->
            Form(modifier) {
                Value(model, activity, "value", secret.name, secret)
                if (shared.hasTwo(secret)) Text("There are two values for this secret. This one was ${saved(secret)}. Choose which one to keep on a Mac.")
                Problems(model)
            }
        }
        code != null -> Page(code.title, close) { CodePage(it, model, code, activity) }
        message != null -> Page("Mail", { mail = null }) { MailPage(it, message) }
        tab == Tab.Projects && open != null -> Page(open.name, { project = null }) { Secrets(it, open, shared) { id -> item = id } }
        tab == Tab.Logins -> Page("Logins", bottom = bar) { modifier ->
            if (shared.logins.isEmpty()) Empty(modifier, "No logins yet", "Share logins with this phone on your Mac, under Devices.")
            else Found(modifier, shared.logins.map { Line(it.id, it.title, it.username) }, search, { text -> search = text }) { id -> item = id }
        }
        tab == Tab.Codes -> Page("Sign-in codes", bottom = bar) { modifier ->
            if (shared.codes.isEmpty()) Empty(modifier, "No sign-in codes yet", "On your Mac, open Devices, choose Edit next to this phone and turn on All sign-in codes.")
            else Found(modifier, shared.codes.map { Line(it.id, it.title, it.detail) }, searchCodes, { text -> searchCodes = text }) { id -> item = id }
        }
        tab == Tab.Projects -> Page("Projects", bottom = bar) { modifier ->
            if (shared.projects.isEmpty()) Empty(modifier, "No projects", "Share projects with this phone on your Mac, under Devices.")
            else LazyColumn(modifier) { items(shared.projects, { it.id }) { one -> ListItem({ Text(one.name) }, Modifier.clickable { project = one.id }) } }
        }
        tab == Tab.Mailbox -> Page("Mailbox", bottom = bar) { modifier ->
            if (model.mails.isEmpty()) Empty(modifier, "No mails yet.", "New ones appear while PassRat is open.")
            else LazyColumn(modifier) { items(model.mails, { it.id }) { one -> MailLine(one) { mail = one.id } } }
        }
        else -> Page("This phone", bottom = bar) { ThisPhone(it, model, activity) }
    }
}

@Composable
private fun Empty(modifier: Modifier, title: String, text: String) = Column(modifier.padding(32.dp), Arrangement.spacedBy(8.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
    Text(title, style = MaterialTheme.typography.titleLarge)
    Text(text, textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
}

private class Line(val id: String, val title: String, val detail: String)

/** A list with a search box. */
@Composable
private fun Found(modifier: Modifier, all: List<Line>, search: String, look: (String) -> Unit, open: (String) -> Unit) {
    val shown = all.filter { it.title.contains(search.trim(), true) || it.detail.contains(search.trim(), true) }
    Column(modifier) {
        OutlinedTextField(search, look, Modifier.fillMaxWidth().padding(horizontal = 16.dp), placeholder = { Text("Search") }, singleLine = true, keyboardOptions = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false))
        LazyColumn(Modifier.weight(1f).imePadding()) {
            if (shown.isEmpty()) item { ListItem({ Text("Nothing found") }) }
            items(shown, { it.id }) { ListItem({ Text(it.title) }, Modifier.clickable { open(it.id) }, supportingContent = if (it.detail.isEmpty()) null else ({ Text(it.detail) })) }
        }
    }
}

@Composable
private fun LoginPage(modifier: Modifier, model: PhoneModel, shared: Shared, login: Login, activity: Activity) = Form(modifier) {
    Quiet("Username")
    Text(login.username, style = MaterialTheme.typography.titleMedium)
    OutlinedButton({ copy(activity, login.username) }) { Text("Copy Username") }
    Value(model, activity, "password", login.title, login)
    if (shared.hasTwo(login)) Text("There are two passwords for this login. This one was ${saved(login)}. Choose which one to keep on a Mac.")
    // Written out in full, because this is the only thing here that opens another app.
    if (login.hasSite) OutlinedButton({
        try { activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(login.site))) } catch (_: ActivityNotFoundException) { model.note = "No browser found." }
    }) { Text("Open ${login.site}") }
    Problems(model)
}

/** Shows the code of this moment after a fingerprint, for 30 seconds. The phone makes it itself. */
@Composable
private fun CodePage(modifier: Modifier, model: PhoneModel, code: Code, activity: Activity) = Form(modifier) {
    var shown by remember(code.id) { mutableStateOf<Digits?>(null) }
    var gone by remember(code.id) { mutableStateOf(0) }
    var copied by remember(code.id) { mutableStateOf(false) }
    if (code.detail.isNotEmpty()) { Quiet("Account"); Text(code.detail, style = MaterialTheme.typography.titleMedium) }
    val text = shown?.let { if (gone < it.seconds) it.now else it.next }
    shown?.let {
        val left = it.seconds - gone
        Text(if (text!!.length == 6) "${text.take(3)} ${text.drop(3)}" else text, fontFamily = FontFamily.Monospace, fontSize = 40.sp, fontWeight = FontWeight.Bold)
        Quiet(if (left > 0) "Changes in $left second${if (left == 1) "" else "s"}" else "New code")
    }
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Button({ if (text != null) { copy(activity, text); copied = true } else model.approve(activity, "Copy the sign-in code for ${code.title}", { model.digits(code) }) { copy(activity, it.now); copied = true } }) { Text(if (copied) "Copied" else "Copy Code") }
        OutlinedButton({ if (shown != null) shown = null else model.approve(activity, "Show the sign-in code for ${code.title}", { model.digits(code) }) { gone = 0; shown = it } }) { Text(if (shown == null) "Show Code" else "Hide Code") }
    }
    Quiet("The clipboard is emptied 45 seconds after you copy. If a site says the code is wrong, check that this phone sets its clock automatically.")
    Problems(model)
    LaunchedEffect(shown) {
        val start = SystemClock.elapsedRealtime()
        while (shown != null) { gone = ((SystemClock.elapsedRealtime() - start) / 1000).toInt(); if (gone >= 30) shown = null else delay(250) }
    }
    LaunchedEffect(copied) { if (copied) { delay(3_000); copied = false } }
}

private fun saved(item: Item) = "saved on ${item.savedOn}, ${DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(((item.savedAt + 978_307_200) * 1000).toLong()))}"

/** Copies or shows one value, after a fingerprint each time. */
@Composable
private fun Value(model: PhoneModel, activity: Activity, what: String, title: String, item: Item) {
    var shown by remember(item.id) { mutableStateOf<String?>(null) }
    var copied by remember(item.id) { mutableStateOf(false) }
    val label = what.replaceFirstChar(Char::uppercase)
    shown?.let { Text(it, fontFamily = FontFamily.Monospace, fontSize = 20.sp) }
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Button({ model.approve(activity, "Copy the $what for $title", { model.open(item) }) { copy(activity, it); copied = true } }) { Text(if (copied) "Copied" else "Copy $label") }
        OutlinedButton({ if (shown != null) shown = null else model.approve(activity, "Show the $what for $title", { model.open(item) }) { shown = it } }) { Text(if (shown == null) "Show $label" else "Hide $label") }
    }
    Quiet("The clipboard is emptied 45 seconds after you copy. Until then other apps can paste it.")
    LaunchedEffect(shown) { if (shown != null) { delay(30_000); shown = null } }
    LaunchedEffect(copied) { if (copied) { delay(3_000); copied = false } }
}

// Mail. Whoever sent it wrote all of it, so it is only ever shown as plain text: nothing to tap, nothing loaded.

@Composable
private fun MailLine(mail: Mail, open: () -> Unit) = ListItem(
    { Text(mail.subject.ifBlank { "(no subject)" }, maxLines = 2, overflow = TextOverflow.Ellipsis) }, Modifier.clickable(onClick = open),
    supportingContent = { Column { Text(mail.from, maxLines = 1, overflow = TextOverflow.Ellipsis); Text(date(mail)) } },
)

private fun date(mail: Mail) = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date((mail.at * 1000).toLong()))

/** A list, because a mail can be far longer than one piece of text can be drawn. */
@Composable
private fun MailPage(modifier: Modifier, mail: Mail) = SelectionContainer(modifier) {
    // 40 lines in each piece.
    val text = remember(mail) { mail.text.lines().chunked(40).map { it.joinToString("\n") } }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { Field("From", mail.from) }
        item { Field("To", mail.to) }
        item { Field("Date", date(mail)) }
        item { Field("Subject", mail.subject) }
        item { Quiet("Text") }
        items(text) { Text(it) }
        if (mail.links.isNotEmpty()) item { Quiet("Links") }
        items(mail.links) { Text(it, fontFamily = FontFamily.Monospace) }
        if (mail.attachments.isNotEmpty()) item { Quiet("Attachments (names only)") }
        items(mail.attachments) { Text(it) }
    }
}

@Composable
private fun Field(name: String, value: String) = Column { Quiet(name); Text(value) }

@Composable
private fun Secrets(modifier: Modifier, project: Project, shared: Shared, open: (String) -> Unit) {
    val all: Map<String, List<Secret>> = shared.secrets.filter { it.project == project.id }.groupBy { it.environment }
    if (all.isEmpty()) return Empty(modifier, "No secrets", "Files in a project aren't shown on a phone.")
    val order = project.environments.filter(all::containsKey) + all.keys.filter { it !in project.environments }
    LazyColumn(modifier) {
        for (environment in order) {
            item(environment) { Text(environment, Modifier.padding(16.dp, 16.dp, 16.dp, 4.dp), style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary) }
            items(all.getValue(environment), { it.id }) { ListItem({ Text(it.name) }, Modifier.clickable { open(it.id) }) }
        }
    }
}

@Composable
private fun ThisPhone(modifier: Modifier, model: PhoneModel, activity: Activity) {
    var erasing by remember { mutableStateOf(false) }
    Form(modifier) {
        Text("Joined", style = MaterialTheme.typography.titleLarge)
        Text("Your Mac decides what is on this phone. Change it there, under Devices. PassRat must be open on the Mac to send changes.")
        OutlinedButton({ model.sync() }) { Text("Check for Changes") }
        Problems(model)
        Text("If you lose this phone", style = MaterialTheme.typography.titleMedium)
        Text("On your Mac, open PassRat, then Devices, and remove this phone. It then gets nothing new, and it deletes everything the next time PassRat is opened with internet.")
        Text("Then change the passwords that were on it.")
        OutlinedButton({ erasing = true }, enabled = !model.busy) { Text("Erase From This Phone", color = MaterialTheme.colorScheme.error) }
        Quiet("Your Mac keeps everything. Remove this phone there too.")
        Quiet("PassRat ${activity.packageManager.getPackageInfo(activity.packageName, 0).versionName} for Android ${Build.VERSION.RELEASE}")
    }
    if (erasing) Sure("Erase PassRat on this phone?", "To use it here again you need a new serial key.", "Erase", { erasing = false }) { model.erase(activity) }
}
