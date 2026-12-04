// Settings (src/settings.rs): drawn from what the app says, and again whenever it says something changed.
const { invoke } = window.__TAURI__.core;
const $ = (id) => document.getElementById(id);
let action = null;

async function draw() {
    const seen = changes;
    const s = await invoke('settings');
    $('version').textContent = s.version;
    $('open-at-login').checked = s.open_at_login;
    $('update-automatically').checked = s.update_automatically;
    $('recordings-folder').textContent = s.recordings_folder;
    $('recordings-folder').title = s.recordings_folder;
    $('use-default').hidden = !s.own_folder;
    const m = s.speech_model;
    $('model-detail').textContent = m.text;
    $('model-detail').classList.toggle('folder-error', m.failed);
    $('model-progress').hidden = !m.bar;
    // No value = the bar that does not know how far it is.
    if (m.percent === null) $('model-progress').removeAttribute('value'); else $('model-progress').value = m.percent;
    $('model-retry').hidden = !m.failed;
    $('auto-transcribe').checked = s.auto_transcribe;
    // No such switch in a build that never runs on a graphics card (Arm64).
    $('built-in-graphics-row').hidden = s.built_in_graphics === null;
    $('built-in-graphics').checked = s.built_in_graphics === true;
    // The saved words, unless something newer was typed or saved meanwhile, or is being typed now.
    if (changes === seen && typing === null && document.activeElement !== $('vocabulary')) $('vocabulary').value = s.vocabulary;
    const days = s.delete_after_days;
    $('delete-old').checked = days !== null;
    $('delete-after').hidden = days === null;
    if (days !== null) $('delete-after').value = String(days);
    const due = days === null || s.delete_due_now === 0 ? ''
        : ` ${s.delete_due_now === 1 ? '1 recording is' : `${s.delete_due_now} recordings are`} that old now: they go within the hour.`;
    $('delete-note').textContent = `Moves recordings and transcripts older than ${days ?? 7} days to the Recycle Bin.${due}`;
    const u = s.update;
    $('update-title').textContent = u.title;
    const checked = u.checked
        ? `Checked ${new Date(u.checked).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' })}.`
        : '';
    $('update-detail').textContent = [checked, u.detail].filter(Boolean).join(' ');
    action = u.action;
    $('update-button').hidden = !u.button;
    $('update-button').textContent = u.button || '';
}

// A switch shows what took, not what was clicked: a refusal leaves it as it was.
$('open-at-login').addEventListener('change', (e) =>
    invoke('set_open_at_login', { on: e.target.checked }).finally(draw));
$('update-automatically').addEventListener('change', (e) =>
    invoke('set_update_automatically', { on: e.target.checked }).finally(draw));
// A folder the app cannot write to is refused, and said so: the next call would not be recorded.
const folderChange = (command) => {
    $('folder-error').hidden = true;
    invoke(command).catch((error) => {
        $('folder-error').textContent = `That folder can’t be used: ${error}`;
        $('folder-error').hidden = false;
    }).finally(draw);
};
$('change-folder').addEventListener('click', () => folderChange('choose_recordings_folder'));
$('use-default').addEventListener('click', () => folderChange('use_default_folder'));
$('model-retry').addEventListener('click', () => invoke('retry_model'));
$('auto-transcribe').addEventListener('change', (e) =>
    invoke('set_auto_transcribe', { on: e.target.checked }).finally(draw));
$('built-in-graphics').addEventListener('change', (e) =>
    invoke('set_built_in_graphics', { on: e.target.checked }).finally(draw));
// "Vocabulary": saved a moment after each pause in typing, and at once on leaving the field or the window
// (its timer goes with the window). `changes` keeps a redraw that began earlier from putting old words back.
let typing = null, changes = 0;
const saveVocabulary = () => {
    clearTimeout(typing);
    typing = null;
    changes++;
    invoke('set_vocabulary', { text: $('vocabulary').value }).catch((error) => console.error(error));
};
$('vocabulary').addEventListener('input', () => {
    changes++;
    clearTimeout(typing);
    typing = setTimeout(saveVocabulary, 400);
});
$('vocabulary').addEventListener('blur', () => typing !== null && saveVocabulary());
window.addEventListener('pagehide', () => typing !== null && saveVocabulary());
$('delete-old').addEventListener('change', (e) =>
    invoke('set_delete_after_days', { days: e.target.checked ? 7 : null }).finally(draw));
$('delete-after').addEventListener('change', (e) =>
    invoke('set_delete_after_days', { days: Number(e.target.value) }).finally(draw));
$('update-button').addEventListener('click', () => action && invoke('update_action', { action }));
// Diagnostics: Windows' own save dialog; the line under it says where it went, or why not.
$('save-diagnostics').addEventListener('click', async () => {
    $('save-diagnostics').disabled = true;
    try {
        const name = await invoke('save_diagnostics');
        $('diagnostics-status').textContent = name ? `Saved as “${name}”. Send it to us with a few words on what went wrong.` : '';
    } catch (error) {
        $('diagnostics-status').textContent = `Not saved: ${error}`;
    } finally {
        $('save-diagnostics').disabled = false;
    }
});
$('open-log-folder').addEventListener('click', () => invoke('open_log_folder'));

// "Copy Setup Command": Claude Code's command with the path of this program; "Copied" for a moment, as "Copy text".
$('copy-setup-command').addEventListener('click', async () => {
    await copy(await invoke('mcp_setup_command'));
    $('copy-setup-command').textContent = 'Copied';
    setTimeout(() => { $('copy-setup-command').textContent = 'Copy Setup Command'; }, 1500);
});
window.__TAURI__.event.listen('settings-changed', draw);
draw();
