# NextToken – Das Sprachmodell-Spiel

Interaktive Klassen-Webapp für **Informatik Klasse 10** (*„Wie Sprachmodelle funktionieren – vom Token zur Halluzination“*).  
Hostbar auf **GitHub Pages**, mit **Supabase** als datensparsamem Backend – komplett ohne externe CDNs, Google Fonts, Tracking-Cookies oder Drittanbieter-Skripte.

## Einrichtung in 5 Schritten

1. **Supabase-Projekt in der EU anlegen**  
   Auf [supabase.com](https://supabase.com) ein neues Projekt erstellen und als Region eine **EU-Region** (z. B. `eu-central-1` Frankfurt) wählen.

2. **Datenbank & Sicherheitsregeln einrichten**  
   Im Supabase-Dashboard auf **SQL Editor → New query** klicken, den gesamten Inhalt von `supabase_setup.sql` einfügen und mit **Run** ausführen. Alle Tabellen, Indizes, Policies und RPC-Funktionen tragen das Präfix `nexttoken_` (z. B. `nexttoken_rooms`, `nexttoken_participants`), sodass bestehende Tabellen im selben Projekt unberührt bleiben.

3. **Projekt-URL und `anon`-Key eintragen**  
   In `index.html` ganz oben im `<script>`-Bereich die beiden Konstanten ausfüllen (zu finden unter **Project Settings → API**):
   ```js
   const SUPABASE_URL = "https://deinprojekt.supabase.co";
   const SUPABASE_ANON_KEY = "dein-public-anon-key";
   ```
   *(Solange beide Werte leer bleiben, startet automatisch der **lokale Demo-Modus** mit 10 simulierten Mitspielerinnen und Mitspielern.)*

4. **Auf GitHub hochladen**  
   Alle Dateien (`index.html`, `.github/workflows/deploy.yml`, `supabase_setup.sql`, `README.md`) in den Branch `main` deines GitHub-Repositories pushen.

5. **GitHub Pages aktivieren**  
   Im Repository unter **Settings → Pages → Build and deployment → Source** die Option **GitHub Actions** auswählen. Die mitgelieferte Workflow-Datei veröffentlicht danach automatisch **nur `index.html`** (inkl. `.nojekyll`).

## Nach dem Unterricht

In der Lehrkraft-Ansicht den Button **„Raum & alle Schülerdaten unwiderruflich löschen“** anklicken und den Raumcode bestätigen. Dadurch werden der Raum sowie sämtliche Teilnehmenden, Runden, Wörter und Stimmen per `DELETE` (`ON DELETE CASCADE`) vollständig aus Supabase entfernt.
