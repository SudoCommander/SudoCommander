# Copilot in SudoCommander

**0.10.0 beta (116)** für Apple Silicon ab macOS 14. Mit **⌃⇧P** oder
dem Sternsymbol öffnest du den Copiloten rechts neben den beiden Panels.
Du kannst Befehle auf Deutsch und Englisch eingeben. Die Sprache der
Bedienoberfläche spielt dafür keine Rolle.

Der Copilot startet **Offline**. Für Dateibefehle brauchst du kein Konto.
Die Taste unter dem Entwurf zeigt, was **⌘↩** auslöst. Prüfe die
Beschriftung vor dem Absenden.

> **Verwende für die Beispiele Testdaten.** Erkennt der Copilot beim
> Kopieren oder Verschieben eine ausgetauschte Quelle, meldet er den
> betroffenen Eintrag. Bereits übertragene Dateien bleiben im Ziel.
> Prüfe vor einem neuen Versuch beide Ordner und die Ergebnisanzeige.
> Mehr dazu unter [Datensicherheit](../ISSUES.md#data-safety).

| Was du tun möchtest | Was ein Modell erhält |
|---|---|
| [Dateien markieren](#eine-datei-nach-namen-markieren), [suchen](#mit-dem-copiloten-suchen), [kopieren](#markieren-und-kopieren-in-einem-auftrag) oder [packen](#dateien-mit-einem-befehl-als-zip-packen) | Bei einem erkannten lokalen Befehl nichts. |
| [Eine Frage stellen](#eine-frage-an-ein-modell-stellen) | Deinen Text, die Sprache, die aktive Seite, die Anzahl der Markierungen und die verfügbaren Aktionen. |
| [Ordner analysieren](#eine-ordnerliste-für-ein-modell-freigeben) | Bei lokaler Auswertung nichts. Beim Senden die Frage und eine Liste mit Namen und Dateieigenschaften. |
| [Dokumente lesen](#dokumente-lesen-und-quellen-prüfen) | Beim lokalen Lesen nichts. Nach eigener Freigabe die Frage und ausgewählte Auszüge mit Dateinamen und Fundstellen. |

Ein unbekannter Befehl kann als Frage an das Modell gehen. Wähle
**Offline**, wenn du das ausschließen möchtest. Die Einstellung lässt
die Updateprüfung und Verbindungen zu Dateiservern unverändert.

## Eine Datei nach Namen markieren

Klicke ins Panel mit dem lokalen Ordner. Gib **markiere kapitel 6** ein.
Wenn dort nur `Kapitel_06.md` passt, prüfe die Vorschau und drücke
**⌘↩**. Die Datei wird zusätzlich markiert. `Kapitel_60.md` und ein
Ordner namens `Kapitel 6` bleiben unberührt.

- Der Copilot erkennt auch **select chapter 6** für `Chapter-006.txt`
  und **markiere den Lektoratsbericht** für `Lektoratsbericht.md`.
  Großschreibung, Leerzeichen, Bindestriche, Unterstriche und führende
  Nullen können abweichen. Ein exakter Name mit Endung hat Vorrang.
- Passt auch `Kapitel-006.pdf`, wähle unter **Datei markieren…** genau
  einen Treffer. Das gilt auch im Direktmodus. Für mehrere Treffer
  verwende ein Muster wie `markiere Kapitel_*.md`.
- Findet **markiere PDF** keinen passenden Namen, kann der Copilot
  `PDF` als Endung lesen. Mit **markiere alle PDF-Dateien** wählst du
  ausdrücklich nach Endung aus.
- Die Namensauswahl prüft die sichtbaren Dateien der aktuellen Liste.
  Bei fehlenden Treffern prüfe den Filter und den aktiven Tab. Auch dann
  bleibt der erkannte Markierbefehl auf dem Mac.

## Lokal markieren, wenn im anderen Panel ein Netzlaufwerk geöffnet ist

Für **Markiere alle .zip Dateien** genügt ein lokaler Ordner im
aktiven Panel. Im anderen Panel kann ein SMB-Ordner geöffnet
sein oder gerade neu geladen werden. Drücke einmal **⌘↩**. Die passenden
sichtbaren Dateien werden zusätzlich markiert. Bestehende Markierungen
bleiben erhalten. Das funktioniert auch mit **Select all ZIP files**.

Auch **Alles markieren**, **Auswahl aufheben** und **Auswahl umkehren**
beziehen sich nur auf das aktive Panel. Beende dort zuerst eine Suche
mit Unterordnern. Wenn du das aktive Panel wechselst, prüfe die Auswahl
neu. Zum Kopieren, Verschieben und Packen per Copilot brauchst du
weiterhin zwei lokale Ordner.

## Ein erster Versuch ohne Konto

1. Öffne zwei lokale Wegwerfordner. Lege links zwei PNG-Dateien und eine
   Textdatei bereit. Lass rechts den Zielordner leer.
2. Klicke ins linke Panel und drücke **⌃⇧P**. Ziehe die Trennlinie
   links vom Copiloten, um seine Breite anzupassen. In schmalen Dateipanels
   steht die Suche unter der Navigation. Wähle **Offline** und lass den
   **Direktmodus** im Zahnrad für diesen Versuch ausgeschaltet.
3. Tippe **Bitte alle PNG kopieren**. Prüfe den Hinweis **Lokaler Befehl**,
   die Trefferzahl 2 und den Pfeil von links nach rechts. Mit der Maus
   über einem Ordnernamen siehst du den ganzen Pfad. Bis hierher wurde
   nichts kopiert.
4. Drücke im Eingabefeld **⌘↩** und wähle im Kopierdialog **Abbrechen**.
   Rechts muss der Ordner leer bleiben. Wiederhole den Auftrag und bestätige
   die Kopie. Nur die beiden PNG-Dateien sollen rechts erscheinen.
   „Kopieren gestartet.“ meldet den Start. Prüfe den Abschluss in der
   Statuszeile und im Zielordner.
5. Gib noch einmal denselben Auftrag ein und wechsle dann das Panel.
   Die bisherige Vorschau verliert ihre Gültigkeit. Ein neuer Auftrag
   verwendet die neue Richtung.

**↩** fügt im Gespräch einen Zeilenumbruch ein. **Esc** gibt den Fokus an die Panels
zurück. **Tab** oder **⇧Tab** aus der Eingabe wechselt zur Gegenseite.
**⌃⇧P** schließt den Copiloten und leert den Entwurf und den Verlauf.

## Alle 28 lokalen Aktionen

Über **…** in der Leiste erreichst du alle Aktionen ohne Konto.
Die Beispiele zeigen den Ablauf mit ausgeschaltetem Direktmodus.
Du kannst die Befehle auch auf Englisch eingeben.

| Eingabe | Wirkung nach Bestätigung |
|---|---|
| Markiere alle PDF-Dateien. | Ergänzt die Auswahl um passende Dateien der aktuellen Liste. |
| Alles markieren | Markiert die angezeigten normalen Dateien und Ordner. |
| Auswahl aufheben | Entfernt die Markierungen. |
| Auswahl umkehren | Kehrt die Auswahl der normalen Dateien um. |
| Auswahl kopieren | Öffnet die Bestätigung für die markierten Einträge und das gegenüberliegende Ziel. |
| Auswahl verschieben | Öffnet die Verschiebebestätigung. Zum Testen nur Wegwerfdaten verwenden. |
| Lege den Ordner Rechnungen an. | Öffnet die Namenseingabe im aktiven Ordner mit dem Vorschlag „Rechnungen“. |
| Mehrfach umbenennen | Zeigt alte und neue Namen der markierten Einträge zur Prüfung. |
| Auswahl als ZIP packen | Fragt nach dem Archivnamen und legt das ZIP auf der Gegenseite an. |
| Zeige den rechten Ordner auch links. | Öffnet links den rechts angezeigten Ordner. |
| Zeige den linken Ordner auch rechts. | Öffnet rechts den links angezeigten Ordner. |
| Vergleiche beide Ordner. | Vergleicht beide ungefilterten Listen und ersetzt die Auswahl durch die Unterschiede. |
| Ordner synchronisieren | Öffnet den Abgleich beider ungefilterter Ordner. Prüfe Richtung und Änderungen im eigenen Dialog. |
| Suche die readme.md Datei | Sucht nach genau diesem Dateinamen im aktiven Ordner und allen Unterordnern. |
| Schnellfilter öffnen | Öffnet den leeren Filter für die aktuelle Liste. |
| Zeige versteckte Dateien an. | Blendet versteckte Einträge in beiden Panels ein. |
| Versteckte Dateien ausblenden | Blendet sie in beiden Panels wieder aus. |
| Nach Name sortieren | Sortiert das aktive Panel nach dem angezeigten Namen. |
| Nach Größe sortieren | Sortiert nach Größe. |
| Nach Datum sortieren | Sortiert nach Änderungsdatum. |
| Nach Typ sortieren | Verwendet die macOS-Spalte „Typ“. Mehrere Endungen können zum gleichen Typ gehören. |
| Aktualisieren | Lädt das aktive Panel neu. |
| Wechsle in den Ordner Versuch | Öffnet den Unterordner im aktiven Tab. |
| Eine Ebene höher | Öffnet den übergeordneten Ordner. |
| Zurück | Öffnet den vorherigen Ordner im Verlauf. |
| Vorwärts | Geht im Verlauf wieder vorwärts. |
| Aktuellen Tab duplizieren | Öffnet den aktuellen Ordner in einem neuen Tab. |
| Seiten tauschen | Tauscht die beiden angezeigten Ordner. Andere Tabs und die Verläufe bleiben auf ihrer Seite. |

Für **Kopieren**, **Verschieben**, **ZIP** und **Mehrfach umbenennen** der
Auswahl brauchst du ausdrückliche Markierungen. Der Cursor allein reicht
nicht. Bei „Kopiere die Markierung nach rechts“ muss die Quelle links
aktiv sein. Verwende zwei lokale Ordner und beende zuerst eine laufende
Suche in Unterordnern. Um eine abgeschlossene Suche zu ersetzen, kannst
du einen neuen Suchauftrag im selben Panel bestätigen.

**Kopiere den Ordner temp nach Test** funktioniert auch mit aktivem Ziel.
Auf genau einer Seite muss der Ordner `Test` geöffnet sein. Auf der
Gegenseite muss genau ein Unterordner `temp` in der Liste stehen.
Der Auftrag umfasst seinen Inhalt. Bei einer Kopie nach Dateimuster gelten
die aktuellen Filter, Unterordner werden dabei ausgelassen. Vorhandene
andere Markierungen bestimmen diese beiden Aufträge nicht.
Bei unklarer Zuordnung, Links oder einer geänderten Auswahl bricht die
Prüfung ab. Für ein frei wählbares Ziel verwende F5 oder F6.

## Den Ordner wechseln

Gib im Copiloten einen Ordnernamen oder einen lokalen Pfad ein. Die
Vorschau zeigt das Ziel. Mit **⌘↩** wechselst du im aktiven Tab dorthin.
Das funktioniert in beiden Modi auch offline.

| Deutsch | Englisch | Ziel |
|---|---|---|
| Wechsle in den Ordner Versuch | Enter folder Versuch | Unterordner `Versuch` |
| Aus dem Ordner herauswechseln | Leave this folder | Eine Ebene höher, wie `cd ..` |
| In Pfad „Versuch/März 2026“ wechseln | Go to "Versuch/März 2026" | Pfad ab dem aktuellen Ordner |
| Wechsle zu ~/Downloads | Go to ~/Downloads | Downloads im eigenen Benutzerordner |
| Wechsle in Pfad /Applications | Go to /Applications | Absoluter lokaler Pfad |
| Zurück | Go back | Vorheriger Ordner im Verlauf |

Unter **… → Navigation → Ordner öffnen** öffnest du den einzelnen markierten
Ordner. Ohne Markierung gilt der Ordner unter dem Cursor. Der Eintrag
`..` ist für **Eine Ebene höher** reserviert. Namen mit „und“ oder „and“
setzt du in Anführungszeichen. Du kannst einen Pfad auch direkt eingeben,
zum Beispiel `../Archiv`, oder `cd` voranstellen.

Die hier gezeigten Befehle prüft der Mac lokal. Auch bei einem fehlenden
Ziel sendet der Copilot diese Eingaben weder als Frage noch als Ordnerliste
ans Modell. Das Modell darf keinen Zielpfad vorgeben. Verwende zwei lokale
Panels außerhalb einer rekursiven Suche. Dateien, symbolische Links, Pakete
und Serveradressen eignen sich nicht als Ziele.

## Mit dem Copiloten suchen

Öffne zwei lokale Ordner. Klicke ins gewünschte Panel und öffne den
Copiloten mit **⌃⇧P**. Die folgenden Aufträge funktionieren auch offline.
Prüfe in der Vorschau Suchbegriff, Ordner und Bereich. **⌘↩** startet
die Suche. Die Treffer und ihre Anzahl erscheinen im aktiven Panel.

Bei längeren Suchen in Unterordnern siehst du unter dem Suchfeld die
Treffer und die bisherige Suchdauer. Beim Durchsuchen der Ordner zeigt
das Panel außerdem den aktuellen Pfad und die Zahl der geprüften Einträge.
Spotlight liefert nur Treffer. Mit **Suche anhalten** oder **Esc** im
Suchpanel behältst du die bisherigen Treffer. Ein zweites **Esc** setzt
die Suche zurück.

Zum Ausprobieren lege links die Dateien `Plan.docx`, `Muster.docx.bak`,
`README.md`, `Alt-README.md` und `README.md.bak` an. Erstelle einen
leeren Ordner `Archiv.docx` und einen zweiten Ordner mit der Datei
`Angebot.DOCX`. Für die Namenssuche genügen leere Dateien. Aktiviere das
linke Panel und warte nach jedem Auftrag das Ende der Suche ab.

1. `such nach allen .docx Dokumenten im aktuellen Ordner und den Unterordnern`
   findet **Plan.docx** und **Angebot.DOCX**. Der Ordner **Archiv.docx**
   und die Sicherung **Muster.docx.bak** bleiben außen vor.
2. `suche die readme.md datei` findet genau **README.md**. Groß- und
   Kleinschreibung sind egal. **Alt-README.md** und **README.md.bak**
   haben andere Namen.
3. `suche alle .docx Dateien nur im aktuellen Ordner` findet nur
   **Plan.docx**. Das entspricht `Find all DOCX files in this folder only`.

Ohne Angabe des Bereichs schließt die Suche Unterordner ein. Für Namen
mit Leerzeichen verwende Anführungszeichen, etwa `Finde „Mein Plan.pdf“`.
Für eine Punktdatei schreibe `Suche die Datei .gitignore` und blende
versteckte Dateien ein. Die Sichtbarkeit im Panel gilt auch für die Suche.

Das Suchfeld oben zeigt den aktiven Filter. `name:readme.md` sucht nach
dem vollständigen Namen, `*.docx` nach der Endung und `kind:file` schließt
Ordner aus. Du kannst den Filter im Feld ändern oder mit **×** löschen.
Die Menüaktionen **Dateien suchen** und **Schnellfilter öffnen** öffnen
weiterhin ein leeres Feld zur freien Eingabe. Bei einem Modellvorschlag
musst du den Suchauftrag noch einmal bestätigen. Bei fehlendem Begriff
fragt der Copilot nach.

## Markieren und kopieren in einem Auftrag

Öffne den Quellordner im aktiven Panel und das Ziel auf der Gegenseite.
Gib **Markiere alle PDF-Dateien und kopiere sie** oder **Select all PDF
files and copy them** ein und drücke einmal **⌘↩**. Der Mac führt den
Befehl auch offline aus.

Im Direktmodus startet die Kopie ohne weiteren
Kopierdialog. Bei ausgeschaltetem Direktmodus bestätigst du den Auftrag
im Kopierdialog. Bei Namenskonflikten entscheidest du in beiden Fällen.

Beim Start markiert der Copilot die sichtbaren passenden Dateien und kopiert
nur diese. Andere Markierungen bleiben erhalten. Filter gelten weiter,
Unterordner werden ausgelassen. **Kopiere alle PDFs** kopiert dieselben
Treffer und lässt die Markierungen unverändert.

## Dateien mit einem Befehl als ZIP packen

Öffne im aktiven Panel den Quellordner und im anderen Panel einen
anderen lokalen Ordner als Ziel. Gib **Verpacke alle PNG-Dateien in ein
ZIP-Paket** oder **Zip all PNG files** ein und drücke einmal **⌘↩**.
Der Copilot erkennt auch **verpacke alle png files in ein zip paket**.
Der Befehl funktioniert offline.

Die Vorschau zeigt das Muster, die Trefferzahl und das Ziel. Der Copilot
packt nur die passenden sichtbaren Dateien der aktuellen Liste in ein
gemeinsames ZIP. Filter gelten weiter. Unterordner, Links und anderweitig
markierte Dateien bleiben außen vor. Mit **Markiere alle PDF-Dateien und
packe sie als ZIP** markierst du die Treffer zusätzlich beim Start.

Im **Direktmodus** entsteht bei mehreren Treffern zum Beispiel
`Bilder.zip` für den Quellordner `Bilder`, bei einem Treffer
`Foto.png.zip` für `Foto.png`. Ist der Name belegt, stoppt der Auftrag.
Bei ausgeschaltetem Direktmodus kannst du den Archivnamen vor dem
Packen ändern oder abbrechen.

## Direktmodus

Schalte am Zahnrad **Direktmodus** ein. Der Blitz und **Direkt** zeigen
den Zustand an. Die Einstellung gilt für diesen macOS-Benutzer und bleibt
beim Wechsel des Modells und nach einem Neustart erhalten. Zum Zurücksetzen
schalte sie am Zahnrad wieder aus. Nur fünf Aktionen verwenden den Modus.

1. **Kopieren**. Leere den Entwurf, markiere links eine Datei und prüfe
   das Ziel. **Jetzt kopieren →** startet die Kopie unmittelbar. Rechts
   dreht sich der Pfeil um. Tippe alternativ **Kopiere die markierten Dateien**
   und drücke einmal **⌘↩**. Die üblichen Rückfragen bei Namenskonflikten bleiben.
2. **Verschieben** wartet auf deine Bestätigung in der Vorschau. Prüfe
   die Richtung und die betroffenen Dateien. Danach entfällt der
   zusätzliche Verschiebedialog.
3. **Neuer Ordner**. Wähle die Aktion über **…**, gib einen einzelnen
   sichtbaren Namen ein und bestätige im Namensfeld mit **↩**.
4. **Nach Muster markieren**. Ändere das vorgeschlagene Muster in
   `*.png`. Prüfe die Trefferzahl. **↩** ergänzt die Markierungen.
5. **Auswahl als ZIP packen**. Prüfe vor dem Bestätigen den Namen auf
   der Gegenseite. Aus `Bild.png` wird `Bild.png.zip`, bei mehreren
   Einträgen bestimmt der Quellordner den Namen. Ein vorhandenes Archiv
   blockiert den Auftrag. Wenn das Volume die sichere Ablage nicht
   unterstützt, verwende den regulären Befehl **Komprimieren**.

Ein Modellvorschlag wartet auch im Direktmodus auf deine Bestätigung.
Ein Wechsel der Einstellung verwirft die vorliegende Vorschau.
Der Direktmodus gibt weder Ordnerlisten noch Dokumente frei.

## Mehrere Einträge umbenennen

Auf exFAT können sich die Kennungen einer neu angelegten Datei je nach
Abfrage unterscheiden. Kann der Copilot eine Datei nicht eindeutig
zuordnen, lässt er sie bei der Ordneranalyse aus. Auch die Vorschau zum
Umbenennen kann dann ausbleiben. Prüfe deshalb, ob die Liste alle
gewünschten Dateien enthält.

Für die Mehrfachumbenennung, mehrstufige Pläne und Berichtsexporte prüft
der Copilot das Zielvolume. Kann es beim Umbenennen vorhandene Dateien
nicht zuverlässig vor Überschreiben schützen, stoppt der Copilot vor der
ersten Änderung. Wähle dann für den Bericht oder die Kopien einen
APFS-Ordner. Benenne die Kopien dort um.

Markiere zwei Testdateien und wähle **Mehrfach umbenennen**. Ergänze
einen gemeinsamen Anfang oder Schluss, ersetze genauen Text oder nummeriere
die Einträge in Listenreihenfolge. Prüfe die alten und neuen Namen in
der Tabelle. Dateiendungen bleiben erhalten. Erst **Umbenennen** im
eigenen Dialog startet die Änderung, auch im Direktmodus.

Belegte oder doppelte Zielnamen blockieren die Änderung. Das kann auch
für reine Änderungen der Großschreibung gelten. Bei einem Abbruch oder
Fehler können schon umbenannte Dateien ihre neuen Namen behalten.
Es gibt keine automatische Rücknahme. Prüfe die Liste anschließend.

## Ordner lokal analysieren

1. Öffne zwei getrennte lokale Testordner. Lege links zwei PDF-Dateien,
   ein Bild mit der Endung `.jpg` und einen Unterordner mit einer weiteren
   PDF-Datei bereit. Die Ordner `PDF` und `JPG` sollen noch frei sein.
2. Aktiviere links den Quellordner. Öffne mit **⌃⇧P** den Copiloten.
   Wähle **… → Ordner analysieren** oder tippe „Analysiere den Ordner“
   und drücke **⌘↩**. Unter **Zahnrad → Ordneranalyse** gilt zunächst
   **Jedes Mal fragen**.
3. Wähle **Aktives Panel** und lass **Unterordner einbeziehen** aus.
   **Liste prüfen** erfasst die oberste Ebene auf diesem Mac. Die weitere
   PDF-Datei im Unterordner sollte fehlen. **Zusammenfassen** zeigt dir
   Anzahl, Größen, Dateitypen und Beispiele. Bei zwei Panels erhältst du
   eine getrennte Übersicht für jede Seite.
4. Probiere **Bereich ändern**. **Markierte Einträge** verwendet deine
   Markierungen. **Ein Ordner** verwendet einen einzelnen markierten
   Ordner oder, ohne Markierung, den Ordner unter dem Cursor.
   **Beide Panels** erfasst zwei verschiedene geöffnete Ordner.
   **Aktives Panel** und **Beide Panels** beziehen auch Dateien ein,
   die ein Schnellfilter ausblendet. Prüfe deshalb immer den Bereich.

Die Liste enthält höchstens 250 Einträge und hat eine Grenze von 24.000
Zeichen. Bei großen Verzeichnissen endet die Prüfung nach höchstens
4.096 untersuchten Einträgen pro Seite. Achte auf die Hinweise zu
Auslassungen und Kürzungen. Versteckte Dateien, Pakete, Links, typische
Schlüsseldateien und als offline oder besonders geschützt erkennbare
Einträge werden übersprungen. Der Copilot liest bei der Analyse keine
Dokumentinhalte. Er kann deshalb beispielsweise den Passwortschutz
innerhalb eines PDF nicht feststellen. Auch reguläre Dateinamen können
vertraulich sein.

## Änderungen zuerst prüfen

Wähle mit aktivem linken Panel **Ordner nach Dateityp planen…**.
Die Vorschau zeigt für das Beispiel zwei neue Ordner und drei
Verschiebungen mit den vollständigen Pfaden. Die PDF-Datei im Unterordner
bleibt an ihrem Platz. Beim ersten Versuch **Abbrechen** wählen und beide
Panels kontrollieren. Danach den Plan erneut erstellen.

Nur Dateien direkt im Quellordner werden nach Endung gruppiert. Jeder
Typ braucht zwei Schritte. Sind mehr als zwölf Typen enthalten, grenze die
Liste über **Markierte Einträge** ein. Ein schon vorhandener Zielordner
blockiert den Plan. Für die tatsächliche Ausführung prüfst du alle Zeilen,
setzt das Häkchen zur einmaligen Freigabe und klickst **Plan ausführen**.
Das gilt auch bei aktivem Direktmodus.

Ein Plan umfasst bis zu 24 Schritte und insgesamt 250 Änderungen
einschließlich neuer Ordner. Er kann direkte Unterordner anlegen, Dateien
kopieren, auf demselben Volume verschieben oder im bisherigen Ordner
unter Beibehaltung der Endung umbenennen. Jede Quelldatei darf nur einmal
vorkommen. Es gibt keine Überschreibung, Löschung oder Verschiebung ganzer
Ordner. Für einen Plan über beide Seiten müssen die Ordner voneinander
getrennt sein.

Bei einer geänderten Liste oder einem Konflikt vor dem Start musst du die
Vorschau erneuern. Bei Abbruch oder Fehler während der Ausführung bleiben
bereits ausgeführte Änderungen bestehen. Der Bericht unterscheidet
**Erledigt**, **Offen** und **Unklar**. Prüfe besonders die unklaren
Pfade im Dateimanager, bevor du einen neuen Auftrag gibst.

## Eine Frage an ein Modell stellen

Wähle unter **Zahnrad → Anbieter** eine Verbindung. Prüfe vor dem
Senden, an wen deine Frage geht. Die App merkt sich deine Wahl.

- **ChatGPT** nutzt deinen ChatGPT-Tarif. Wähle **Mit ChatGPT fortfahren**
  und prüfe Konto, Arbeitsbereich und Freigabe im Standardbrowser. Nach
  der Rückkehr bestätige den Nutzungshinweis und wähle ein angebotenes
  Modell. Im Kontomenü kannst du weitere Konten hinzufügen oder wechseln.
- **API-Schlüssel** verwendet eine eigene Abrechnung. Prüfe die
  HTTPS-Basisadresse. Sie endet vor `/chat/completions`. Wer diesen
  Dienst betreibt, erhält auch den Schlüssel. Gib ihn nur ins geschützte
  Feld ein und wähle **Verbindung sichern**.
- **Lokales Modell** setzt einen laufenden, kompatiblen Dienst auf dem
  eigenen Mac voraus, etwa unter `http://127.0.0.1:1234/v1`. Ein Schlüssel
  ist optional. Prüfe, ob der gewählte Dienst Daten speichert oder
  weiterleitet. Wähle **Verbindung sichern**.

Der runde Pfeil lädt die Modellliste. Bei API und lokalem Dienst kannst du
auch eine Modell-ID eintippen. Eine frei eingetippte ID wird nach der ersten
erfolgreichen Anfrage dauerhaft gespeichert. Die Verbindung muss die
erwartete strukturierte Antwort liefern. Es gibt keinen automatischen
Wechsel zu einem anderen Dienst.

### ChatGPT-Konto laden

Wenn du den Copiloten mit gespeichertem Anbieter **ChatGPT** wieder
öffnest, kannst du lokale Befehle ausführen, ohne das Konto aus dem
Schlüsselbund zu laden. Steht unter deiner Frage **ChatGPT-Konto laden**,
lädt **⌘↩** nur das Konto. Dein Entwurf bleibt erhalten. Prüfe anschließend
Konto und Modell und sende die Frage gesondert ab.

Ein aktiver Wechsel von einem anderen Anbieter zu ChatGPT lädt das Konto
direkt. Bei einer API oder einem lokalen Dienst kann die App bereits beim
Wiederöffnen den gespeicherten Schlüssel lesen. Auch die Prüfung oder
Erneuerung einer Sitzung kann einen Schlüsselbunddialog auslösen. Gib das
Schlüsselbundpasswort ausschließlich in einem vertrauenswürdigen Dialog
von macOS ein. Bei der Anmeldung oder einem Kontowechsel kann dein
Entwurf verloren gehen.

### Eine Frage senden

Probiere **Welche Taste öffnet den Kopierdialog in SudoCommander?** aus.
Das Modell erhält bei einer gewöhnlichen Frage keine automatisch
angehängten Dateinamen, Pfade, Inhalte oder früheren Nachrichten.
Was du selbst eintippst, wird mitgesendet. Bereits übertragene Angaben
lassen sich durch Abbrechen nicht zurückholen.

Ein Modellvorschlag benötigt eine eigene Bestätigung. Entscheidend ist die
lokale Vorschau. Prüfe das tatsächliche Ergebnis im Dateimanager. Der
Verlauf umfasst höchstens 20 Nachrichten.

### Abmelden und Schlüssel entfernen

Der Mac speichert ChatGPT-Zugänge und API-Schlüssel im lokalen
Schlüsselbund. Schließen und **Offline** lassen die Zugänge bestehen.

- Wähle im Zahnrad das gewünschte ChatGPT-Konto und **Abmelden**.
  Prüfe die Rückmeldung. Nach erfolgreicher lokaler Abmeldung kann der
  Kontoname weiterhin erscheinen. Die Registrierung und andere Konten
  bleiben erhalten. Falls der Widerruf beim Dienst unbestätigt bleibt,
  prüfe den Zugriff in den ChatGPT-Einstellungen.
- Für API und lokalen Dienst gilt **Schlüssel entfernen** jeweils für
  den Anbieter und die Basisadresse. Um eine frühere Adresse auszuwählen,
  trage sie erneut ein, lass das Schlüsselfeld leer und klicke auf
  **Verbindung sichern**. Das leere Feld allein löscht keinen Schlüssel.
  Beim Anbieter bleibt der Schlüssel gültig, bis du ihn dort widerrufst.

## Eine Ordnerliste für ein Modell freigeben

Öffne **Ordner analysieren**. Für einen Test mit beiden Panels kannst du
„Erstelle rechts den Ordner Kursunterlagen und kopiere alle PDFs dorthin“
eingeben. Wähle **Beide Panels**, prüfe die Liste, die Frage und den
angezeigten Empfänger. **Liste einmal senden** überträgt die Frage und
die gelisteten relativen Namen mit Nummern, Seiten, Typen, Größen,
Änderungszeiten und Angaben zum Umfang der Liste. Die absoluten Pfade in
der Vorschau und die Dateiinhalte werden nicht angehängt. Eine Antwort
kann eine Erklärung, eine Rückfrage oder einen Plan ergeben. Alle
vorgeschlagenen Änderungen müssen durch die lokale Prüfung und deine
einmalige Freigabe.

Unter **Zahnrad → Ordneranalyse** kannst du **Aktives Panel** oder
**Beide Panels** als Standard festlegen. Das spart die erste Rückfrage.
Die zusätzliche Einstellung **Listenprüfung bei getippten Ordneranfragen
überspringen** ist anfangs aus. Ist sie aktiv, sendet **Liste senden**
oder **⌘↩** bei einer erkannten Ordnerfrage die Liste der obersten
Ebene direkt. Auch durch den Schnellfilter ausgeblendete Namen können
enthalten sein. Die Eingabe allein sendet nichts.

Der orange Hinweis zeigt den Bereich und den Empfänger. Die Freigabe
gilt **auch für künftig geöffnete Ordner** mit demselben Bereich,
Zugang und Modell. Zum Widerrufen schalte die Einstellung wieder aus
oder wähle **Jedes Mal fragen**. **Ordner analysieren** über die Leiste
und Rückfragen des Modells führen immer zur Listenprüfung.

Eine gewöhnliche Frage kann bereits mit deinem eingegebenen Text beim
Modell sein, wenn dieses um eine Liste bittet. Beginne bei vertraulichen
Namen daher über **Ordner analysieren**. Prüfe die Namen auch bei einem
lokalen Dienst.

## Dokumente lesen und Quellen prüfen

Für einen ersten Versuch reichen zwei erfundene Kursbeschreibungen als
Textdateien. Ergänze eine Zeile „Interne Notiz“ in einer der Dateien.
So kannst du sehen, ob deine Kürzung beim Versand erhalten bleibt.

1. Öffne den Copiloten mit **⌃⇧P**. Wähle **Dokumente analysieren…**
   über das Dokument mit Lupe oder das Menü **…**. In der normalen
   Ordnerliste führt **Dokumente lesen…** zur gleichen Dateiauswahl.
2. Wähle den Bereich. Lass **Unterordner einbeziehen** zunächst aus.
   **Dateiliste anzeigen** prüft Namen und Dateieigenschaften. Es gelten
   die Grenzen der [Ordneranalyse](#ordner-lokal-analysieren).
3. Entferne Häkchen bei Dateien, die du nicht einlesen möchtest.
   Bei mehr als 16 passenden Dateien wählst du selbst oder über
   **Erste 16 auswählen**. Aktiviere bei Bedarf die lokale Texterkennung
   für gescannte PDF-Seiten. Erst **Auswahl lokal lesen** liest Inhalte.
4. Wähle links einen Auszug und markiere rechts „Interne Notiz“.
   Drücke die Löschtaste. Das Original bleibt unverändert. **Original
   wiederherstellen** setzt diesen Auszug zurück. Über das Häkchen
   links schließt du ihn ganz aus. Prüfe auch die Dateinamen und
   Fundstellen, etwa die Blattnamen einer Arbeitsmappe. Bei gleichen
   Dateinamen hilft die Dateinummer aus der Liste.

Bis hierher funktioniert alles **offline**. Für einen Bericht wähle vor
dem Öffnen der Dokumentanalyse eine [Verbindung](#eine-frage-an-ein-modell-stellen)
und ein Modell mit Unterstützung für strukturierte Antworten.

5. Prüfe den Empfänger und deine Frage. Probiere etwa „Fasse jede
   Schulung einzeln zusammen. Nenne Zielgruppe, Lernziele und
   Voraussetzungen. Welche Angaben fehlen in den Unterlagen?“
6. Setze **Einmalig freigeben** und klicke **Auszüge und Frage senden**.
   Übertragen werden deine Frage und die angehakten Auszüge mit Nummer,
   Dateiname, Fundstelle und dem angezeigten Text. Änderungen an Frage,
   Auszügen, Auswahl oder Modell heben die Freigabe auf. Der Direktmodus
   und die Freigabe für Ordnerlisten gelten hier nicht. Ein bereits
   übermittelter Text lässt sich durch Abbrechen nicht zurückholen.
   Der Dienst kann Daten trotz der Einstellung `store=false` aufbewahren.
7. Klicke im Ergebnis auf **Quelle 1** oder die passende andere
   Quellennummer. Rechts steht der tatsächlich übermittelte Text.
   Prüfe, dass die entfernte Notiz fehlt. Die App prüft die Nummern
   und verlangt für den ersten Bericht mindestens einen Verweis pro
   gesendetem Dokument. Ob eine Quelle die Aussage inhaltlich stützt,
   musst du selbst beurteilen.

### Rückfragen und Bericht

**Rückfrage stellen…** öffnet die zuletzt für dieses Ergebnis gesendeten
Auszüge einschließlich deiner Kürzungen. Prüfe sie erneut. Eine Rückfrage
wie „Für welche Schulungen brauche ich Excel-Vorkenntnisse?“ kann sich
auf einzelne Unterlagen beziehen. Frühere Fragen und Antworten werden
nicht mitgeschickt. Über **Deine Frage** wechselst du zwischen Ergebnissen.
Nach dem Schließen des Fensters bleibt die Zusammenfassung mit Verweisen
im temporären Gespräch. Das Schließen des Copiloten leert es.

**Bericht speichern…** bietet Word, Excel und Markdown an. Wähle einen
lokalen Ordner und einen freien Dateinamen. Frage, Ergebnis und Fundstellen
stehen im Bericht. Die Auszüge werden nicht als Anhang beigefügt. Die
Antwort selbst kann vertrauliche Aussagen aus den Unterlagen wiedergeben.
Excel enthält eigene Blätter für Ergebnisse und Quellen.

Speichere außerhalb der beiden geöffneten Verzeichnisse, wenn du noch
Rückfragen stellen oder Dateien neu ordnen möchtest. Eine veränderte
Liste kann eine neue Analyse erforderlich machen. Weitere Formate eines
fertigen Berichts kannst du auch dann noch speichern.

**Umbenennen planen…** übernimmt bei eindeutiger Zuordnung den Titel
und behält die Dateiendung. **Sortieren planen…** schlägt neue
Themenordner auf der jeweiligen Seite vor. Beides öffnet eine eigene
[Änderungsvorschau](#änderungen-zuerst-prüfen). Prüfe die Zuordnung und
alle Zielpfade. Erst die gesonderte Freigabe und Ausführung ändern Dateien.

### Was die Vorschau erfassen kann

- **PDF** liefert Seiten und bei Bedarf lokale Texterkennung für
  Bildseiten. Maximal 200 Seiten und 30 OCR-Versuche pro PDF. Seiten mit
  potenziell abdeckenden Anmerkungen werden übersprungen. Textschichten
  können unsichtbaren Text enthalten. Verlasse dich bei vertraulichen
  Inhalten nie allein auf eine optische Abdeckung.
- **Word (.docx)** liefert Absätze, Überschriften und Tabellenzeilen.
  Die Fundstelle nennt die Absatznummer einer Überschrift.
- **Excel (.xlsx)** liefert Blätter, Zelladressen und gespeicherte Werte.
  Formeln werden nicht berechnet. Ergebnisse können veraltet sein,
  Datumsangaben und Zahlen als Rohwerte erscheinen.
- **PowerPoint (.pptx)** liefert Folientext und Präsentationsnotizen.
- **TXT, CSV, MD und Markdown** liefern Zeilenbereiche. Verwende UTF-8
  oder UTF-16 mit Byte-Reihenfolgezeichen. Die Prüfung umfasst die
  ersten 100.000 Zeichen.

Kennwortgeschützte Dokumente, alte Office-Binärformate, Makroformate und
Bildtext in Office-Dateien werden nicht unterstützt. Erkannte ausgeblendete
Elemente werden ausgelassen. Manche Inhalte können fehlen, andere trotz
Ausblendung lesbar sein. Beachte die **Hinweise** vor der Freigabe.

Pro Durchgang sind bis zu 16 Dateien mit je 32 MiB möglich. Pro Datei
werden höchstens 180 Auszüge und 90.000 Textzeichen angeboten. Pro Anfrage
gelten 120 Auszüge und 60.000 Zeichen einschließlich Namen und Fundstellen.
Die Zählung verwendet UTF-16, sodass einzelne Zeichen doppelt zählen können.
**Auswahl begrenzen** nimmt reihum angehakte Auszüge aus den einzelnen
Dateien auf, solange Platz ist. Prüfe die Teilmenge vor dem Senden.

## Wenn ein Auftrag nicht startet

- **Die Panels haben sich geändert.** Prüfe das aktive Panel, die
  Markierungen und die Richtung. Warte, bis beide Ordner geladen sind.
  Korrigiere den Auftrag oder wähle die Aktion erneut.
- **Zwei lokale Ordner erforderlich.** Beende eine Suche mit
  Unterordnern über **×** und öffne zwei lokale Ordner. Für reine
  Markierbefehle genügt das aktive lokale Panel.
- **Antwort unvollständig oder ungültig.** Aus dieser Antwort hat der
  Copilot keine Aktion vorbereitet. Prüfe die Modellwahl und die
  Unterstützung für strukturierte Antworten. Für einen Dateibefehl
  kannst du auch eine [lokale Aktion](#alle-28-lokalen-aktionen) wählen.
- **Auftrag gestartet, Ergebnis unklar.** Prüfe die Statuszeile, die
  Quelle und das Ziel vor einem neuen Versuch. Bereits ausgeführte
  Änderungen können bestehen bleiben. Vermeide gleichzeitige Änderungen
  an denselben Dateien in anderen Programmen.
