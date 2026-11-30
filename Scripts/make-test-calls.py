"""Synthetic 3-track calls for the language check: TTS turns (macOS `say`), room side on the mic
track, call side on the system track, the call's echo in the mic (60 ms, -12 dB) and a little room
noise — the shape the app records. Writes <out>/<scenario>.m4a (tracks: mix, mic, system) +
<scenario>.ref.json (who said what, when). Dev-only; needs numpy and ffmpeg.

  python3 -I Scripts/make-test-calls.py /tmp/calls
  .build/release/transcript-test --out /tmp/calls/out /tmp/calls/*.m4a

Scenarios: ru↔en, ru↔de (sides in different languages), uk, en, de. 2026-11-05: every side locked its
own language, 100% of the scripted words came back on the right side (uk far side: 85% before the
"main voice is never small" fix, 100% after; one word misspelt)."""
import json, os, subprocess, sys, wave
import numpy as np

OUT = sys.argv[1]
SR = 48000
SCENARIOS = {
    'ru-en': ('Milena', 'Samantha', [
        ('room', 'Добрый день, коллеги. Давайте начнём, у нас сегодня три вопроса по релизу.'),
        ('call', 'Hi everyone. Sounds good, I have a short update on the payment page.'),
        ('room', 'Отлично. Скажите, когда вы планируете закончить тестирование новой версии?'),
        ('call', 'We expect to finish testing by Thursday, and then we can ship it on Monday.'),
        ('room', 'Хорошо, тогда я предупрежу команду поддержки и подготовлю список изменений.'),
        ('call', 'Great, please also send me the final numbers from last week when you have them.'),
        ('room', 'Договорились, пришлю сегодня вечером. Спасибо всем, до встречи.'),
        ('call', 'Thank you, talk to you soon. Bye.'),
    ]),
    'ru-de': ('Milena', 'Anna', [
        ('room', 'Привет. Мы получили ваше письмо и хотим уточнить пару деталей по договору.'),
        ('call', 'Hallo, kein Problem. Welche Details möchten Sie besprechen?'),
        ('room', 'Во-первых, срок оплаты. Нам удобнее платить в конце каждого месяца.'),
        ('call', 'Das ist für uns in Ordnung. Wir schicken die Rechnung am ersten Tag des Monats.'),
        ('room', 'Прекрасно. И второй вопрос: кто будет отвечать за поддержку после запуска?'),
        ('call', 'Unser Team übernimmt den Support in den ersten drei Monaten nach dem Start.'),
        ('room', 'Спасибо, это всё, что я хотел узнать. Хорошего дня.'),
        ('call', 'Vielen Dank, Ihnen auch einen schönen Tag.'),
    ]),
    'uk-uk': ('Lesya', 'Lesya', [
        ('room', 'Добрий день. Розкажи, будь ласка, як просувається робота над новою сторінкою.'),
        ('call', 'Привіт. Дизайн уже готовий, зараз ми додаємо переклади на всі мови.'),
        ('room', 'Чудово. Коли можна буде подивитися першу версію на тестовому сервері?'),
        ('call', 'Думаю, завтра після обіду. Я напишу тобі, щойно все буде викладено.'),
        ('room', 'Добре, домовились. Тоді завтра я проведу перевірку разом з командою.'),
        ('call', 'Гаразд, дякую. До зв’язку.'),
    ]),
    'en-en': ('Samantha', 'Daniel', [
        ('room', 'Good morning. Can you hear me well? I would like to go through the plan for next week.'),
        ('call', 'Morning. Yes, I can hear you fine. Go ahead, I have the document open.'),
        ('room', 'First, the landing page needs new texts, and the legal team has to review them.'),
        ('call', 'Right. I can send the texts to legal today, so we get the answer by Wednesday.'),
        ('room', 'Perfect. Second, the analytics dashboard still shows the old numbers for October.'),
        ('call', 'I will ask the data team to refresh it. It should be fixed before the weekend.'),
        ('room', 'Thanks a lot. That is all from my side.'),
        ('call', 'Thank you. Have a good day.'),
    ]),
    'de-de': ('Anna', 'Flo (German (Germany))', [
        ('room', 'Guten Tag. Ich wollte kurz über den Zeitplan für das nächste Quartal sprechen.'),
        ('call', 'Hallo. Gerne, ich habe gerade Zeit. Was ist Ihnen wichtig?'),
        ('room', 'Wir müssen die neue Version bis Ende Januar veröffentlichen.'),
        ('call', 'Das ist knapp, aber machbar, wenn wir die Tests früher beginnen.'),
        ('room', 'Gut, dann plane ich die Tests für die zweite Dezemberwoche ein.'),
        ('call', 'Einverstanden. Ich informiere das Team noch heute.'),
    ]),
}

def tts(voice, text, path):
    subprocess.run(['say', '-v', voice, '-o', path, '--file-format=WAVE', '--data-format=LEI16@48000', text], check=True)
    w = wave.open(path)
    x = np.frombuffer(w.readframes(w.getnframes()), dtype='<i2').astype(np.float32) / 32768
    return x

os.makedirs(OUT, exist_ok=True)
rng = np.random.default_rng(7)
for name, (room_voice, call_voice, turns) in SCENARIOS.items():
    room, call, ref, t = [], [], [], 1.0
    pieces = []
    for i, (side, text) in enumerate(turns):
        x = tts(room_voice if side == 'room' else call_voice, text, os.path.join(OUT, '_turn.wav'))
        pieces.append((side, int(t * SR), x)); ref.append({'side': side, 'start': round(t, 2), 'text': text})
        t += len(x) / SR + 0.7
    n = int((t + 1.0) * SR)
    mic, sysa = np.zeros(n, np.float32), np.zeros(n, np.float32)
    for side, s, x in pieces:
        (mic if side == 'room' else sysa)[s:s + len(x)] += x * (0.25 if side == 'room' else 0.5)
    d = int(0.06 * SR)
    mic[d:] += 0.25 * sysa[:-d]                                      # the call through the room, -12 dB
    mic += rng.normal(0, 10 ** (-62 / 20), n).astype(np.float32)     # room noise floor
    mix = np.clip(0.8 * sysa + 2.5 * mic, -1, 1)
    files = []
    for lab, sig in (('mix', mix), ('mic', mic), ('system', sysa)):
        p = os.path.join(OUT, '_%s.f32' % lab); sig.astype('<f4').tofile(p); files.append(p)
    args = ['ffmpeg', '-v', 'error', '-y']
    for p in files: args += ['-f', 'f32le', '-ar', str(SR), '-ac', '1', '-i', p]
    args += ['-map', '0', '-map', '1', '-map', '2', '-c:a', 'aac', '-b:a', '64k',
             '-disposition:a:0', 'default', '-disposition:a:1', '0', '-disposition:a:2', '0',
             os.path.join(OUT, name + '.m4a')]
    subprocess.run(args, check=True)
    json.dump({'room_voice': room_voice, 'call_voice': call_voice, 'turns': ref},
              open(os.path.join(OUT, name + '.ref.json'), 'w'), ensure_ascii=False, indent=1)
    print(name, '%.0f s' % t, len(turns), 'turns')
for f in os.listdir(OUT):
    if f.startswith('_'): os.remove(os.path.join(OUT, f))
