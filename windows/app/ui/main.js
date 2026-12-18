// The main window (index.html): the status card follows call detection (src/detect.rs) and stops or
// starts a recording; the switch is auto-capture (src/settings.rs); the list
// shows the Recordings folder (src/recordings.rs), as the Mac's "Recent recordings" does.
import { lang, t } from './language.js';
const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const draw = ({ text, live, recording, auto_capture }) => {
    document.getElementById('status').textContent = text;
    document.querySelector('.status-dot').classList.toggle('status-dot-live', recording);
    const note = document.querySelector('.status-note');
    note.hidden = live;
    note.textContent = auto_capture ? t('Ready to record when a call starts.') : t('Calls are not recorded by themselves. The switch below turns it on.');
    document.getElementById('stop').hidden = !recording;
    document.getElementById('record').hidden = !live || recording;
    document.getElementById('auto-capture').checked = auto_capture;
};
const status = () => invoke('call_status').then(draw);

// The Mac's words and formats (RecordingsListView): "Nov 27, 2026, 09:00 · 12 min 05 s".
const when = new Intl.DateTimeFormat(lang, { month: 'short', day: 'numeric', year: 'numeric', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });
const weekday = new Intl.DateTimeFormat(lang, { weekday: 'long' });
const two = (n) => String(n).padStart(2, '0');
const length = (seconds) => {
    const total = Math.round(seconds), h = Math.floor(total / 3600), m = Math.floor(total % 3600 / 60), s = total % 60;
    return h > 0 ? t('{} h {} min', h, two(m)) : m > 0 ? t('{} min {} s', m, two(s)) : t('{} s', s);
};
// Today, Yesterday, within a month "07.07 Tuesday", older "19.07.2006".
const dayTitle = (day, today) => {
    const yesterday = new Date(today); yesterday.setDate(today.getDate() - 1);
    // A month back as the Mac's calendar counts it: Mar 31 → Feb 28, not into March.
    const monthAgo = new Date(today.getFullYear(), today.getMonth() - 1, Math.min(today.getDate(), new Date(today.getFullYear(), today.getMonth(), 0).getDate()));
    if (+day === +today) return t('Today');
    if (+day === +yesterday) return t('Yesterday');
    const dm = `${two(day.getDate())}.${two(day.getMonth() + 1)}`;
    return day < monthAgo ? `${dm}.${day.getFullYear()}` : `${dm} ${weekday.format(day)}`;
};
const startOfDay = (date) => new Date(date.getFullYear(), date.getMonth(), date.getDate());

const icon = (paths) => `<svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths}</svg>`;
const icons = {
    queued: icon('<circle cx="8" cy="8" r="6"/><path d="M8 4.5V8l2.5 1.5"/>'),
    done: icon('<path d="M3 3.5h10a1 1 0 0 1 1 1v6a1 1 0 0 1-1 1H7l-3 2.5v-2.5H3a1 1 0 0 1-1-1v-6a1 1 0 0 1 1-1Z"/><path d="M5 6.5h6M5 8.5h4"/>'),
    failed: icon('<path d="M8 2.5 14 13H2L8 2.5Z"/><path d="M8 6.5v3M8 11.2v.1"/>'),
    copy: icon('<rect x="5.5" y="5.5" width="8" height="8" rx="1"/><path d="M10.5 3.5V3a1 1 0 0 0-1-1h-6a1 1 0 0 0-1 1v6a1 1 0 0 0 1 1h.5"/>'),
    copied: icon('<path d="m3.5 8.5 3 3 6-7"/>'),
    export: icon('<path d="M8 10V2.5M5 5.5l3-3 3 3"/><path d="M3 9.5v3a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1v-3"/>'),
    stop: icon('<circle cx="8" cy="8" r="6"/><rect x="6" y="6" width="4" height="4" fill="currentColor"/>'),
    transcribe: icon('<path d="M3 3.5h10a1 1 0 0 1 1 1v6a1 1 0 0 1-1 1H7l-3 2.5v-2.5H3a1 1 0 0 1-1-1v-6a1 1 0 0 1 1-1Z"/><path d="M8 5.5v4M6 7.5h4"/>'),
};

let modelReady = false;
// Running or waiting: its sign, a stop sign under the pointer (style.css); a click stops it.
const stopButton = (className, title, svg, row) =>
    button(`badge stops ${className}`, t('{}. Click to stop.', title), svg + icons.stop, () => invoke('stop_transcript', { path: row.path }), t('{}. Stop transcribing', title));
const badge = (row) => {
    switch (row.transcript) {
        case 'done':
            return button('badge', t('Open transcription'), icons.done, () => invoke('open_transcript', { path: row.path }));
        case 'failed':
            return button('badge badge-failed', t('Transcription failed. Click to retry.'), icons.failed, () => invoke('retry_transcript', { path: row.path }), t('Retry transcription'));
        // Left for the person ("Transcribe automatically" off): a click queues it.
        case 'none':
            return button('badge', t('Transcribe'), icons.transcribe, () => invoke('retry_transcript', { path: row.path }));
        case 'running':
            return stopButton('spinner', t('Transcribing'), '', row);
        default:
            return stopButton('', modelReady ? t('Transcription queued') : t('Waiting for speech recognition to be ready'), icons.queued, row);
    }
};
const element = (tag, props) => Object.assign(document.createElement(tag), props);
const button = (className, title, svg, onClick, label = title) => {
    const b = element('button', { type: 'button', className: `icon-button ${className}`, title, ariaLabel: label, innerHTML: svg });
    b.addEventListener('click', () => onClick().catch((error) => console.error(error)));
    return b;
};

// "Copy text": the transcript with what it is on top (name, when, how long), ready to paste into a
// chat with an AI. The old way if the clipboard API says no; the focus goes back where it was.
const copy = async (text) => {
    try {
        await navigator.clipboard.writeText(text);
    } catch {
        const area = element('textarea', { value: text }), was = document.activeElement;
        document.body.append(area);
        area.select();
        const done = document.execCommand('copy');
        area.remove();
        was?.focus();
        if (!done) throw new Error('the clipboard said no');
    }
};
const copyButton = (row) => {
    const b = button('badge', t('Copy text'), icons.copy, async () => {
        await copy(`${row.name}\n${meta(row)}\n\n${await invoke('transcript_text', { path: row.path })}`);
        Object.assign(b, { innerHTML: icons.copied, title: t('Copied'), ariaLabel: t('Copied') });
        setTimeout(() => Object.assign(b, { innerHTML: icons.copy, title: t('Copy text'), ariaLabel: t('Copy text') }), 1500);
    });
    return b;
};
// "Export…": the transcript as Markdown, SRT or VTT. The format is picked in Windows' save dialog
// (src/recordings.rs). A failure stays on the button with its reason, until the next click.
// What it last said is kept by recording, not on the button: the dialog's closing brings the window
// back, and the list is then drawn again with new buttons.
const exportSaid = new Map();
const exportSay = (path, said) => {
    if (said) exportSaid.set(path, said); else exportSaid.delete(path);
    refresh();
};
const exportButton = (row) => {
    const said = exportSaid.get(row.path);
    return button(`badge${said?.failed ? ' badge-failed' : ''}`, said?.title ?? t('Export…'), said?.svg ?? icons.export, async () => {
        exportSaid.delete(row.path);
        try {
            if (!await invoke('export_transcript', { path: row.path, heading: meta(row) })) return exportSay(row.path, null);
            const done = { svg: icons.copied, title: t('Exported') };
            exportSay(row.path, done);
            setTimeout(() => exportSaid.get(row.path) === done && exportSay(row.path, null), 1500);
        } catch (error) {
            exportSay(row.path, { svg: icons.failed, title: t('Couldn’t export. {}', error), failed: true });
        }
    });
};

// "Nov 27, 2026, 09:00 · 12 min 05 s", and how far its transcription is while it runs.
const meta = (row) => `${when.format(new Date(row.started))} · ${length(row.seconds)}` +
    (row.progress == null ? '' : ` · ${t('Transcribing: {}%', row.progress)}`);
// The running row, for its percent (src/transcription.rs tells it without a new look at the list).
let running = null;

const list = async () => {
    const listing = await invoke('recordings');
    // What "Export…" said of a recording that is gone goes with it.
    for (const path of [...exportSaid.keys()]) if (!listing.rows.some((row) => row.path === path)) exportSaid.delete(path);
    modelReady = listing.model_ready;
    document.getElementById('model-line').hidden = !listing.model;
    document.getElementById('model-text').textContent = listing.model ?? '';
    document.getElementById('model-retry').hidden = !listing.model_retry;
    document.getElementById('empty').hidden = listing.rows.length > 0;
    const today = startOfDay(new Date());
    const groups = [];
    let shownDay = null;
    running = null;
    for (const row of listing.rows) {
        const started = new Date(row.started), day = startOfDay(started);
        if (+day !== shownDay) {
            shownDay = +day;
            groups.push(element('h3', { className: 'day-title', textContent: dayTitle(day, today) }));
            groups.push(element('div', { className: 'card recording-group' }));
        }
        const line = element('div', { className: 'recording-row' });
        const text = element('div', { className: 'recording-text' });
        const info = element('span', { className: 'recording-meta', textContent: meta(row) });
        text.append(element('span', { className: 'recording-name', textContent: row.name, title: row.name }), info);
        if (row.transcript === 'running') running = { row, info };
        const controls = row.transcript === 'done' ? { copy: copyButton(row), export: exportButton(row) } : {};
        controls.badge = badge(row);
        for (const [name, control] of Object.entries(controls)) control.dataset.key = `${name} ${row.path}`;
        line.append(text, ...Object.values(controls));
        groups[groups.length - 1].append(line);
    }
    // The control that had the keyboard keeps it through the redraw.
    const focused = document.activeElement?.dataset.key;
    document.getElementById('list').replaceChildren(...groups);
    // (Without scrolling: a list the person scrolled must not jump back to the control.)
    if (focused) document.querySelector(`[data-key="${CSS.escape(focused)}"]`)?.focus({ preventScroll: true });
};
// Two changes close together give one look, and looks go one after another: an older answer never
// paints over a newer one.
let pending = null, looking = Promise.resolve();
const refresh = () => {
    pending ??= setTimeout(() => {
        pending = null;
        looking = looking.then(list).catch((error) => console.error(error));
    }, 100);
};

document.getElementById('open-settings').addEventListener('click', () => invoke('open_settings'));
document.getElementById('stop').addEventListener('click', () => invoke('stop_recording'));
document.getElementById('record').addEventListener('click', () => invoke('start_recording'));
// A switch shows what took, not what was clicked: a refusal leaves it as it was.
document.getElementById('auto-capture').addEventListener('change', (e) =>
    invoke('set_auto_capture', { on: e.target.checked }).catch((error) => console.error(error)).finally(status));
document.getElementById('open-folder').addEventListener('click', () => invoke('open_recordings_folder'));
document.getElementById('model-retry').addEventListener('click', () => invoke('retry_model'));
// "Transcribe a file…": Windows' open dialog. Files dropped on the window go the same way (src/import.rs).
document.getElementById('transcribe-a-file').addEventListener('click', () =>
    invoke('transcribe_a_file').catch((error) => console.error(error)));
// The line about an import: "Importing a file…" while it goes; a file that could not be read is said
// for a while, then the line goes by itself.
let importSaid = null;
listen('import-changed', ({ payload }) => {
    const line = document.getElementById('import-line');
    clearTimeout(importSaid);
    line.textContent = payload.text;
    line.hidden = !payload.text;
    if (payload.done && payload.text) importSaid = setTimeout(() => { line.hidden = true; }, 10000);
});
// "Today" moves on by itself: a look each time the window comes back.
window.addEventListener('focus', refresh);
// Listening first: a change between the two would otherwise be lost.
listen('call-changed', (event) => draw(event.payload)).then(status);
listen('recordings-changed', refresh).then(refresh);
listen('transcription-progress', ({ payload }) => {
    if (running?.row.path !== payload.path) return;
    running.row.progress = payload.percent;
    running.info.textContent = meta(running.row);
});
