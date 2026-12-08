# 🎓 Vorlesung – Live-Transkription ohne Zeitlimit

Eine Mac-App, die Vorlesungen **live mitschreibt**: ohne Abo, ohne 30-Minuten-Grenze
und ohne Cloud. Die Spracherkennung (OpenAI Whisper `large-v3-turbo`) läuft komplett
lokal auf deinem MacBook. Auf Apple-Silicon-Macs (M1–M4) nutzt sie dafür die GPU (MLX).

- **Live-Text** während der Vorlesung, mit Zeitmarken
- **Kein Zeitlimit**: läuft so lange, wie du willst
- **Pause** (z.B. zwischen zwei Vorlesungsblöcken): Mikrofon aus, danach im selben Transkript weiter
- **Transkript bearbeiten**, auch schon während der Aufnahme: Sätze direkt im Text ändern oder löschen, Absätze mit × entfernen
- **Jura-Schreibweise**: „Paragraf 823 Absatz 1 BGB“ wird automatisch zu „§ 823 Abs. 1 BGB“
- **Suchen & Ersetzen** (⌘F), auf Wunsch als dauerhafte Korrektur für Fachbegriffe
- **Anhören**: Zeitmarke anklicken, die Aufnahme spielt die Stelle ab und markiert dabei wortgenau mit
- **Ordner** (z.B. „Makro“, „Strafrecht AT“), Seitenleiste sortierbar nach Datum oder Ordner
- **Archiv aufräumen**: Vorlesungen über „⋯“ umbenennen, verschieben oder löschen (Papierkorb)
- **Platzsparend**: Aufnahmen werden nach dem Ende automatisch komprimiert (~15 MB statt 115 MB pro Stunde)
- **Speichern unter…** als Word (.docx), Text, Markdown, Untertitel (.srt) oder Audio (.wav)
- **Archiv** aller Vorlesungen in der Seitenleiste
- **Aufnahmen & Videos** (MP3, M4A, MP4, MOV …) per Drag & Drop nachträglich transkribieren
- **Fachbegriffe** angeben (z.B. „Eigenwert, Determinante, Prof. Müller“) für die richtige Schreibweise
- **Absturzsicher**: Text und Audio werden laufend gespeichert, der Mac bleibt während der Aufnahme wach
- Die Audioaufnahme bleibt als Backup erhalten
- **Energiesparmodus** (Standard): etwa ⅓ der Rechenlast, kühler Mac, längerer Akku; der Text erscheint dafür 20–30 s später
- **Hell/Dunkel** per Knopf oben rechts (ohne Auswahl folgt die App dem macOS-Design)

## Installation (einmalig, ca. 5 Minuten)

Voraussetzung: Python 3.10 oder neuer. Falls nicht vorhanden, am einfachsten mit
[Homebrew](https://brew.sh):

```bash
brew install python@3.12
```

Dann im Terminal:

```bash
git clone https://github.com/luca22303/Transcription.git
```

```bash
cd Transcription && ./install_mac.sh
```

Das Skript richtet eine eigene Python-Umgebung ein, erstellt **Vorlesung.app** im
Programme-Ordner und lädt einmalig das Sprachmodell (~1,6 GB). Danach startest du die
App wie jede andere (Spotlight: ⌘ Leertaste → „Vorlesung“).

Beim ersten Start fragt macOS nach dem **Mikrofon-Zugriff**. Bitte erlauben.
(Später änderbar unter Systemeinstellungen › Datenschutz & Sicherheit › Mikrofon.)

**Aktualisieren:** `git pull && ./install_mac.sh`

## Benutzung

1. **Neue Aufnahme** → Name der Vorlesung eingeben (z.B. „Analysis I“)
2. Optional: Fachbegriffe eintragen. Sie werden pro Vorlesung gemerkt.
3. **Aufnahme starten**. Der Text erscheint mit wenigen Sekunden Verzögerung.
4. **Pause** → dann entweder **Weiter** (gleiche Vorlesung, gleiche Datei) oder **Beenden & speichern**
5. Text korrigieren (siehe unten) → **Speichern unter…** → Format wählen

### Pause

Während der Pause ist das Mikrofon wirklich aus (der orange Punkt in der Menüleiste
verschwindet), es wird nichts aufgenommen. Was bis zur Pause gesagt wurde, wird noch fertig
erkannt. Mit **Weiter** geht es im selben Transkript und in derselben Audiodatei weiter; die
Zeitmarken zählen die aufgenommene Zeit, passen also weiter zur `aufnahme.wav`.

### Transkript bearbeiten

Sobald ein Absatz erkannt ist, kannst du in den Text klicken und ihn ändern, auch während die
Aufnahme noch läuft. Einzelne Sätze löschst du einfach mitten im Absatz, mit dem **×** rechts
neben einem Absatz entfernst du ihn ganz (mit „Rückgängig“). Änderungen werden automatisch
gespeichert und gelten für alle Formate (.docx, .txt, .md, .srt). Die unbearbeitete Fassung bleibt
als `transkript-original.md` im Ordner der Vorlesung erhalten.

### Paragraphen & Fachbegriffe

- **§-Schreibweise**: Gesprochene Normen werden automatisch umgewandelt, z.B.
  „Paragraf 812 Absatz 1 Satz 1 erste Alternative BGB“ → „§ 812 Abs. 1 S. 1 Alt. 1 BGB“,
  „Paragrafen 823 und 826“ → „§§ 823 und 826“, „Artikel 20 Absatz 3 Grundgesetz“ → „Art. 20 Abs. 3 GG“,
  „in Verbindung mit“ → „i.V.m.“, „STGB“ → „StGB“.
- **Suchen & Ersetzen** mit ⌘F oder der Lupe. Mit **„Künftig automatisch korrigieren“** merkt sich
  die App die Ersetzung (z.B. „Mehr Wert“ → „Mehrwert“) und korrigiert sie in allen künftigen
  Aufnahmen. Der Begriff wird außerdem bei den Fachbegriffe der Vorlesung ergänzt, damit Whisper ihn
  gleich richtig erkennt. Die gespeicherten Korrekturen findest du unter „Neue Aufnahme“.
- Ältere Transkripte: in der Suchleiste **„§ & Korrekturen anwenden“**.

### Anhören

Klick auf eine Zeitmarke spielt die Aufnahme ab dieser Stelle ab, z.B. um ein falsch erkanntes Wort
zu prüfen. Das gerade gesprochene Wort wird dabei markiert, und zwar **wortgenau**: Beim Abspielen
wird nur der gespielte Absatz noch einmal analysiert (etwa 1–2 Sekunden, der nächste Absatz wird
schon vorab berechnet). Bis das Ergebnis da ist, wird die Stelle aus den Satzzeiten geschätzt.
Auch bearbeitete Absätze funktionieren: „§“ bekommt die Zeit von gesprochenem „Paragraf“, selbst
eingetippte Wörter werden zwischen ihre Nachbarn gelegt. Während der Vorlesung kostet das nichts –
gerechnet wird nur beim Anhören (nicht während einer laufenden Aufnahme).
Der Player kann 5 Sekunden zurückspringen und schneller abspielen (bis 2×).

### Ordner & Sortierung

Beim Start einer Aufnahme kannst du einen **Ordner** angeben. Für eine Vorlesung, die du schon
einmal aufgenommen hast, wird er automatisch vorgeschlagen. Oben in der Seitenleiste sortierst du
nach **Datum** (neueste/älteste zuerst) oder gruppierst nach **Ordner** (A–Z/Z–A). Über „⋯“ lässt
sich eine Vorlesung nachträglich in einen anderen Ordner verschieben.

### Speicherplatz

Während der Aufnahme wird verlustfrei als WAV gespeichert (absturzsicher, ~115 MB/h). Erst wenn
die Vorlesung fertig transkribiert ist, wandelt die App die Aufnahme im Hintergrund in M4A um
(~15 MB/h, eine 4-Stunden-Aufnahme in unter einer Minute). Sprache klingt danach praktisch
gleich, und auch die Erkennung bleibt gleich gut (im Test identische Fehlerrate), falls du eine
Datei neu transkribieren willst. Ältere WAV-Aufnahmen werden beim nächsten App-Start ebenfalls
komprimiert. Während eine Aufnahme läuft, wird nie komprimiert.

### Archiv

Über **„⋯“** neben einer Vorlesung in der Seitenleiste kannst du sie umbenennen oder löschen.
Gelöschte Vorlesungen landen im Papierkorb des Macs.

Alle Vorlesungen landen außerdem automatisch in `~/Vorlesungen/`:

```
~/Vorlesungen/2026-11-10_10-15_Analysis-I/
├── transkript.md     ← mit Zeitmarken
├── transkript.txt    ← reiner Text (gut für ChatGPT/Claude zum Zusammenfassen)
├── transkript.srt    ← Untertitel
├── transkript-original.md  ← unbearbeitete Fassung (erst nach dem ersten Bearbeiten)
├── aufnahme.m4a      ← Audio (~15 MB pro Stunde; während der Aufnahme aufnahme.wav)
└── info.json
```

### Energiesparmodus

Ist standardmäßig an (Schalter über „Aufnahme starten“). Whisper rechnet jeden Abschnitt
immer als 30-Sekunden-Fenster, egal wie kurz er ist. Der Sparmodus schickt deshalb längere
Abschnitte (20–28 s) statt kurzer (6–25 s) und versucht unsichere Stellen seltener neu.
In einem Test mit 5 Minuten Sprache brauchte das **etwa ⅓ der Rechenzeit**, und die Erkennung
war durch den längeren Zusammenhang sogar etwas genauer. Einziger Nachteil: Der Text erscheint
20–30 Sekunden nach dem Gesagten.

### Tipps für den Hörsaal

- Möglichst **weit vorne** sitzen. Das eingebaute MacBook-Mikrofon reicht dann gut aus.
- Den **Deckel offen** lassen. Beim Zuklappen schaltet macOS das Mikrofon ab.
- Am Netzteil oder mit vollem Akku: Die Erkennung braucht etwas Strom (bei M-Chips wenig).

### Online-Vorlesungen (Zoom, Teams, Panopto-Livestream)

Um den **Systemton** statt des Mikrofons aufzunehmen, brauchst du den kostenlosen
virtuellen Audiotreiber [BlackHole](https://existential.audio/blackhole/):

```bash
brew install blackhole-2ch
```

**Einmalig einrichten:**

1. Programm **Audio-MIDI-Setup** öffnen → unten links „+“ → **Gerät mit mehreren Ausgängen erstellen**
2. Dort zuerst deine **Lautsprecher/Kopfhörer** anhaken, dann **BlackHole 2ch**
3. Bei **BlackHole 2ch** das Häkchen **„Driftkorrektur“** setzen (sonst kann der Ton nach einiger Zeit knacken)

**Vor jeder Online-Vorlesung:**

1. Systemeinstellungen › Ton › Ausgabe: das **Gerät mit mehreren Ausgängen** wählen (du hörst weiterhin alles)
2. In Zoom/Teams als Lautsprecher **„Wie System“** einstellen, nicht direkt die MacBook-Lautsprecher
3. In der Vorlesung-App als Audioquelle **BlackHole 2ch** auswählen

Gut zu wissen:

- Solange das Gerät mit mehreren Ausgängen aktiv ist, funktionieren die **Lautstärketasten nicht**
  (eine macOS-Einschränkung). Die Lautstärke regelst du dann in Zoom/Teams selbst.
- Aufgenommen wird nur, was aus dem Lautsprecher kommt, also die Vortragenden, nicht dein eigenes Mikrofon.
- Kommt nichts an, zeigt die App nach ein paar Sekunden einen Hinweis. Meist ist dann noch
  die normale Tonausgabe gewählt.
- Nach der Vorlesung die Tonausgabe wieder auf die Lautsprecher zurückstellen.

### Aufzeichnungen & Videos

Datei auf das Feld „Aufnahme oder Video hier ablegen“ ziehen. Das Transkript erscheint
live und landet ebenfalls im Archiv. Unterstützt werden alle gängigen Formate
(MP3, M4A, WAV, MP4, MOV, MKV, WebM …).

## Terminal-Befehle (optional)

Nach der Installation gibt es auch einen Befehl `vorlesung`
(`~/Library/Application Support/Vorlesung/venv/bin/vorlesung`):

| Befehl | Was es tut |
|---|---|
| `vorlesung` | App öffnen |
| `vorlesung live "Analysis I"` | Im Terminal aufnehmen, Strg+C zum Beenden |
| `vorlesung datei aufnahme.m4a` | Datei transkribieren |
| `vorlesung geraete` | Mikrofone/Eingänge auflisten |

Nützliche Optionen: `-m small` (kleineres, schnelleres Modell), `-l en` (englische Vorlesung),
`-p "Fachbegriffe"`, `-d BlackHole` (Audioquelle), `-o Ordner`.

## Wie es funktioniert

```
Mikrofon ──► Aufnahme-Thread ──► aufnahme.wav (laufend gespeichert)
                  │
                  ▼
        Schnitt an Sprechpausen (6–25 s)
                  │
                  ▼
        Silero-VAD: Stille überspringen
                  │
                  ▼
   Whisper large-v3-turbo (MLX auf der Apple-GPU)
   + Kontext der letzten Sätze + deine Fachbegriffe
                  │
                  ▼
   Filter gegen typische Whisper-„Halluzinationen“
   („Untertitel im Auftrag des ZDF“ & Co.)
                  │
                  ▼
   transkript.md/.txt/.srt  +  Live-Ansicht in der App
```

Aufnahme und Erkennung laufen getrennt. Falls die Erkennung kurz hinterherhinkt, geht
trotzdem kein Ton verloren.

| Mac | Backend | Modell (Standard) |
|---|---|---|
| Apple Silicon (M1–M4) | MLX (GPU) | `large-v3-turbo` |
| Intel-Mac | faster-whisper (CPU) | `small` |

Die App läuft nur lokal (`127.0.0.1`). Nichts wird hochgeladen, und andere Webseiten
können sie nicht fernsteuern.

## Probleme?

- **„Kein Ton vom Mikrofon“**: Mikrofon-Zugriff für „Vorlesung“ erlauben (Systemeinstellungen ›
  Datenschutz & Sicherheit › Mikrofon), dann die App neu starten.
- **App startet nicht**: Log ansehen mit `open ~/Library/Logs/Vorlesung.log`
- **Text hinkt hinterher**: anderes rechenintensives Programm schließen, oder im Terminal mit
  einem kleineren Modell starten: `vorlesung live -m medium`
- **„App ist beschädigt“ / nicht verifiziert**: Rechtsklick auf die App → Öffnen

## Entwicklung

```bash
python3 -m venv .venv && source .venv/bin/activate
```

```bash
pip install -e . pytest && pytest
```

`vorlesung app --browser` öffnet die Oberfläche im Browser statt im App-Fenster.
