# Lieblingsdöner

## Zweck & Links

- Anzeigename „Lieblingsdöner“ (Robins Entscheidung vom 09.11.2026), unter dem App-Icon und als `short_name` kurz „Döner“. Slug `doener`, Bundle-ID und Domain bleiben.
- Döner-Community für iOS, Android und Web aus einer Flutter-Codebase, Server in Dart, Befehlszeile `doener` in `cli/`. Web und API laufen unter https://doener-api.pleasance.org (Landingpage unter `/` und `/en`, API unter `/api/v1`, Web-App unter `/app`).
- Coolify auf VPS 1, Projekt `pleasance-doener`, Datenbank `doener-db`.
- Öffentlicher TestFlight-Link: https://testflight.apple.com/join/nJJ5wARs (externe Gruppe „Erste Tester“). Er steht als `APP_DOWNLOAD_URL` in Coolify und in der Mail einer Einladung ohne Android. `/i/<code>` und `/b/<placeId>` führen statt dorthin zur Bewerbung, weil ohne Konto nichts geht.
- Fachliche Regeln und der geplante Umbau: README.md.

## Checks

```sh
bash scripts/check-comments.sh &&
(cd packages/doener_models && dart pub get && dart analyze && dart test) &&
(cd server && dart pub get && dart analyze && dart test) &&
(cd cli && dart pub get && dart analyze && dart test && mkdir -p build && dart compile exe bin/doener.dart -o build/doener) &&
(cd app && flutter pub get && flutter analyze && flutter test)
```

Browser-Tests mit lokalem Server und Testläden aus `server/tool/seed_dev.dart` (README, „Einzeln“). `npm install --no-save --prefix tool playwright`, dann `TEST_API_URL=http://127.0.0.1:8080 node --test tool/ux.test.mjs`.
Für die Flutter-Webtests zusätzlich `cd app && flutter build web --no-web-resources-cdn`, im lokalen Wegwerfserver `WEB_DIR=../app/build/web`, `SIGNUP_ALLOWLIST` und `REVIEW_EMAIL` auf admin@pleasance.org sowie einen synthetischen sechsstelligen `REVIEW_CODE` setzen. Nur für diese Testinstanz denselben Testwert als `TEST_REVIEW_CODE` an den Test übergeben und `TEST_API_URL=http://127.0.0.1:8080 node --test tool/app-ux.test.mjs` im Repo ausführen.

Bei Layoutänderungen die Geräteprüfkriterien in README.md, „Fenstergrößen, Tablets und Foldables“, anwenden. Resize-Tests ersetzen keine Geräte-/Simulatorprüfung; offene Plattformchecks im Abschluss nennen.

Server- und CLI-Tests brauchen Postgres über `TEST_DB_PORT` (README, „Tests“), sonst überspringen sie sich.

Die CI kompiliert zusätzlich iOS ohne Signing, Secrets oder Upload auf dem Standardrunner `xcode-27`, fest mit Xcode 27.1 und iOS-27.1-SDK. Das prüft die native Kompilierung für iPhone und iPad, keine Gerätebedienung. Der signierte Mobile-Workflow verwendet denselben Standardrunner und dieselbe feste Toolchain. Beide prüfen Xcode- und SDK-Version vor dem Build und wählen keine RC/Beta automatisch aus.

## Deploy

- Ein Push auf `main`, der `server/`, `packages/`, `app/`, `updates/` oder das `Dockerfile` ändert, baut per `deploy.yml` das Image `ghcr.io/robinchoice/doener-api` (Web-Build und Server) und deployt es über die Coolify-API.
- Push-Commits mit `[no-store-upload]` überspringen Mobile-Builds und Store-Uploads; der native iOS-Probe-Build in der CI und der Web/API-Deploy laufen weiter.
- `mobile.yml` baut die iOS-App für TestFlight und die Android-App für den internen Play-Test bei jedem Push auf `main`, der `app/`, `packages/` oder `mobile.yml` ändert. Das Repo ist öffentlich, die Actions-Minuten kosten nichts.
- Externe Tester (TestFlight-Gruppe „Erste Tester“, Public Link) bekommen nicht jeden Build: TestFlight mailt allen bei jedem Build, der der Gruppe zugeordnet wird. Zugeordnet und zur Beta-Prüfung eingereicht wird nur der Build eines Release-Tags `v*` (Job `testflight-release` in `mobile.yml`, `server/tool/testflight_release.dart`), und den setzt ein Agent nur auf Robins Anstoß. Alle anderen Builds landen nur in der internen Gruppe „Doener App Pioniere“.
- Außerdem bei Tags `v*` und von Hand: `gh workflow run Mobile` baut iOS und Android, `gh workflow run Mobile -f platform=android` nur Android.
- Android liefert zwei Artefakte: `doener-android-aab` für Play und `doener-android-apk` (signiert mit dem Upload-Key). Bei Tags `v*` und Läufen von Hand landet die APK zusätzlich mit `version.json` im öffentlichen GitHub-Release `android-latest`, dorthin leitet `/android` (Landingpage, Login-Mail für Android, Update-Hinweis in der App). Ein Lauf von Hand veröffentlicht also an alle Android-Tester. Dazu kommen die Symbole der verschleierten Builds, `symbols-android` und `symbols-ios`, 90 Tage lang. Der Upload in den internen Play-Test läuft erst, wenn die Repo-Variable `PLAY_UPLOAD=true` gesetzt ist, also nach dem ersten Upload von Hand in der Play Console.
- `secrets.yml` scannt jeden Push auf jedem Branch mit gitleaks, ohne Pfadfilter.
- Prüfen: `gh run watch`. Der Deploy-Job ist erst grün, wenn `https://doener-api.pleasance.org/api/v1/health` den Commit als `revision` meldet.
- Nach grünem Deploy fotografiert `tool/screenshots.mjs` die Landingpage (`/`, `/en`, Desktop und Handy) nach `docs/screenshots/` als WebP, der Bot committet geänderte Bilder mit `[skip ci]` auf `main`. `/app` bleibt draußen, es braucht ein Login. Wegen des Bot-Commits vor dem nächsten Push holen. Lokal: `npm install --no-save --prefix tool playwright && node tool/screenshots.mjs [url]`.

## Fallen

- Secret-Scan: Gitleaks 8.30.1 liest zusätzlich zu `--gitleaks-ignore-path` auch `.gitleaksignore` aus dem Checkout. `secrets.yml` ersetzt diese Datei deshalb ebenfalls durch die Fassung aus `CONFIG_REF`, bei Fork-PRs also aus dem Base-Commit.
- Die Adresse `doener-api.pleasance.org` bleibt für ausgelieferte Mobile-Clients erhalten. API-Änderungen müssen mit ihnen kompatibel bleiben.
- Ausgelieferte Builds bis 1.0.9 scheitern an unbekannten Namen von Bewertungspunkten, auch in `newRatings`/`newItems`. Neue `RatingItem`s kommen deshalb in `RatingItem.newerItems`, das JSON trägt sie in `newerRatings`/`newerItems`. Builds danach überspringen dort unbekannte Namen, die Liste reicht also für alle weiteren Punkte. Ältere Builds, die eine Bewertung bearbeiten, löschen deren neuere Punkte und Angaben wie `halal`, weil sie sie nicht mitschicken.
- Google rechnet die Places-Suche nach den Feldern der Feldmaske ab. Ein Enterprise-Feld wie `regularOpeningHours` in `_searchFields` macht jede Suche teurer und schrumpft das Freikontingent von 5.000 auf 1.000 im Monat. Öffnungszeiten deshalb nur über Place Details (`_placeFields`). Die Tagesquoten im Google-Projekt (infra.md) passen zu `prefetchRequestsPerRun`, beide zusammen ändern.
- Der Maps-JavaScript-Key der Web-Version (`GOOGLE_MAPS_WEB_KEY`) ist per Referrer auf die Domains beschränkt. Neue Domain: Referrer im Google-Projekt ergänzen.

- Die Bestenliste eines Jahres friert der Zeitplan `best_of` am 1. Januar einmal ein (`best_of_years` merkt sich das Jahr). Wer die Regeln ändert und ein Jahr neu rechnen will, löscht dessen Zeilen in `best_of` und `best_of_years`, dann rechnet der nächste Lauf es neu.
- `active_place_view` blendet dauerhaft geschlossene Läden aus aktuellen Listen aus. `place_view` bleibt für Historie, Feed und direkte Ladenaufrufe erhalten. Die App synchronisiert über `/places?includeClosed=true` auch den Schließstatus bereits gecachter Läden und filtert `isClosed` nur bei Karte, Suche und der Auswahl zum Einchecken.
- Update-Pflicht (README, „Update-Pflicht“): `MIN_BUILD_IOS`/`MIN_BUILD_ANDROID` in Coolify erst anheben, wenn ein neuerer Build bei allen Testern angekommen ist, sonst sperrt es sie aus. Ein neuer `--build-number` in `mobile.yml` braucht dieselbe Zahl in `--dart-define=BUILD_NUMBER`.
- Die Landingpage lädt Schrift und Wortmarke aus dem Flutter-Build (`/assets/assets/…`). Wer Assets in `app/pubspec.yaml` verschiebt, muss die Pfade in `server/lib/src/landing.dart` nachziehen.
- Ein Push ist nur ein Signal mit Art und Ereignis-ID, den Text holt das Gerät mit seinem Geräteschlüssel von `/push-events/:id` (README, „Push“). Keine Namen, Läden oder anderen Inhalte in den Push, auch nicht als Notlösung. Die neutralen Texte stehen zweimal: `neutralPushText` in `doener_models` und im Service Worker `app/web/firebase-messaging-sw.js`.
- **`OPRF_KEY` nie tauschen, sobald Nummern bestätigt sind.** Jeder `users.phone_key` hängt an ihm, ein neuer Schlüssel macht alle unauffindbar. Nur bei einem Leck: neuen Wert setzen und `UPDATE users SET phone_key = NULL`, dann bestätigen alle neu. Client (`packages/doener_models/lib/discover.dart`) und Server müssen byte-kompatibel zu RFC 9497 bleiben, die Testvektoren prüfen das.
- **Keine Verschlüsselung in Dart unter `app/lib`.** `ITSAppUsesNonExemptEncryption` ist `false`; AES-GCM für die Boxen der Adressbuch-Suche läuft deshalb im Betriebssystem (Kanal `com.robinchoice.doener/crypto`: CryptoKit in `AppDelegate.swift`, javax.crypto in `MainActivity.kt`). Eine Chiffre aus pointycastle o. ä. in der App bräuchte die Verschlüsselungserklärung für Frankreich. Server und CLI dürfen pointycastle nutzen.
- Push läuft über Firebase. Die Firebase-Konfiguration steht fest in `app/lib/src/core/push.dart`, nur die API-Keys kommen per `--dart-define=FIREBASE_API_KEY` aus der CI. iOS nutzt dafür den Maps-Key `GOOGLE_MAPS_IOS_KEY`, der dazu auch Firebase Installations und FCM-Registrierung erlaubt. Den Web-Key setzt das `Dockerfile` zusätzlich in `firebase-messaging-sw.js` ein.

## Konventionen

- Regressionstests: Ein Bugfix kommt mit einem Test, der ohne den Fix fehlschlägt, benannt nach dem Symptom (`test('regression: …')` bzw. `testWidgets('regression: …')`). Keine Ticketnummern.
- Kommentare beschreiben die Regel, nicht ihre Geschichte; die steht im Git. `scripts/check-comments.sh` prüft Kommentare in Dart unter `app/lib` und `server/lib`: keine Issue-/PR-Nummern, externen Pfade, fehlenden Markdown-Dateien oder Savor-/Thread-/Session-IDs. Verlaufserzählung gibt eine Warnung. Fehlalarme durch Umformulieren lösen.
- Deutsche Texte ohne Gendern: keine Sternchen, kein „jede und jeder“ und kein generisches Maskulinum, sondern Formulierungen, die kein Gendern brauchen: „Kontakte“, „An 12 Adressen senden“, „Zum Testen einladen“. Das gilt für App, Web, Mails, Rechtsseiten, Store-Texte und Bildunterschriften. Bezeichner im Code bleiben. Wo Deutsch und Englisch vorhanden sind, beide pflegen.

- Das Repo ist öffentlich, auch seine CI-Logs. `secrets.yml` scannt jeden Push und PR mit gitleaks (README, „Secret-Scan“). Fehlalarme eng abfangen, per Fingerprint in `.gitleaksignore` oder per Pfad und Regel in `.gitleaks.toml`, nie eine Regel ganz abschalten. Ein echter Fund ist schon öffentlich: das Secret sofort rotieren.
- Keine Secrets im Client: Alles in Web-Bundle und App lässt sich auslesen, mit LLMs auch aus kompilierten Apps. Berechtigungen prüft nur der Server. Die Maps- und Firebase-Keys im Client sind per Referrer, Bundle-ID bzw. Paketname beschränkt. Release-Builds der App laufen mit `--obfuscate --split-debug-info`, das macht sie kleiner und nimmt Klassen- und Funktionsnamen heraus, ist aber kein Schutz. Weitere Verschleierung (String-Verschlüsselung, kommerzielle Tools) nicht. Stacktraces symbolisieren: README, „Deployment“.
- Für Agenten lesbar (README, „Für Agenten“): Jede öffentliche Seite mit eigenem Inhalt steht in `publicPages` in `server/lib/src/agents.dart`, mit Titel, Beschreibung und Inhalt als Markdown, auf Deutsch und Englisch. Daraus entstehen `/llms.txt`, `/llms-full.txt` und `<seite>.md`. Eine neue öffentliche Seite kommt im selben Zug dazu. Hinein kommt nur, was jeder ohne Login sieht: keine einzelnen Bewertungen (auch keine Zitate), keine Profile, keine Einladungen, nichts unter `/app` oder `/api`.
- CLI (README, „CLI“): Jedes Kern-Feature bekommt im selben Zug einen Befehl in `cli/lib/src/commands` nach dem Beispiel `nearby.dart`, mit Text und `--json` und einem Test in `cli/test/cli_test.dart`. Die CLI spricht nur mit der HTTP-API, nie mit der Datenbank, so gelten Rechte, Rate-Limits und die Registrierungssperre. Agenten melden sie nur mit admin@pleasance.org an (`login-link doener | cli/build/doener login --link -`), nie mit Kundenkonten.

## Abweichungen vom Standard

- knip wird nicht übernommen, weil es den Dart-/Flutter-Stack nicht prüft.

- Update-Mails heißen hier „Neuigkeiten“ und erscheinen auch als Karte auf Start (Robins Entscheidung vom 22.10.2026). Opt-in auf der Karte und in den Einstellungen statt unter dem Login, ohne Bestätigungsmail, weil die Adresse durch den Login bestätigt ist. Nur Deutsch, ohne Bild, wie die App. Admin-Seite in der App (Profil → Neuigkeiten) statt `/admin/updates`, Entwürfe als `updates/*.md` mit `# Titel`. Der Versand läuft in der API (siehe Zeitpläne unten). Veröffentlichen darf nur ein Admin, kein Agent.

- Passkeys aus starter bleiben vorerst aus: Für den bisherigen reinen Dart-Server ist keine ausreichend geprüfte, gepflegte WebAuthn-Bibliothek gefunden. `passkeys_server` 1.0.0 prüft in `verifyRegistration`/`verifyLogin` weder Origin noch Ceremony-Typ oder User-Presence-/User-Verification-Flags; die letzte Änderung stammt vom 01.10.2025. Das gepflegte [`fido2`](https://pub.dev/packages/fido2) 2.0.1 benötigt dagegen Rust und eine native FFI-Bibliothek im Server-Image. Robin hat am 25.10.2026 entschieden, Passkeys bis zum Öffnen der Registrierung zurückzustellen (Wiedervorlage im Backlog). Dann neu prüfen, ob es eine reine Dart-Bibliothek mit vollständigen Prüfungen gibt, sonst fido2 freigeben lassen und starter 48d8aa7, c12ba8f, 8e26694 und 86a7828 übernehmen. Keine eigene WebAuthn-Kryptografie und kein Ausweichen auf eine alte Bibliotheksversion.
- Registrierung: Neue Konten nur über `SIGNUP_ALLOWLIST` und Robins Freischaltung (Profil → Testzugang statt `/invite`, Bewerbungen von der Landingpage). Freundes-Links verbinden nur bestehende Konten, damit Tester niemanden weiter hereinholen (Robins Entscheidung vom 15.10.2026, nimmt die vom Vormittag zurück). Der Server prüft bei `/auth/login` (keine Mail an Fremde) und noch einmal bei `/auth/verify`.
- TestFlight: Das Freischalten unter Profil → Testzugang lädt iPhones über die App Store Connect API in „Erste Tester“ ein, der Key liegt dafür auch in Coolify (`ASC_*`).

- Zeitpläne laufen in der API statt in einem eigenen Worker: Jede Instanz fragt jede Minute `runSchedule` (Tabelle `schedules`), der atomare Claim lässt genau eine den Job ausführen. Ein neuer Job bekommt seine Zeile per Migration. Ein Worker als zweite Coolify-Anwendung bräuchte Kopien von DB-Zugang und Google-Key, die Agenten über die Coolify-API nicht lesen können.
- Benachrichtigungen (starter 18ad613, Robins Freigabe vom 25.10.2026 mit Glocke): Pause, Ruhezeiten, Zusammenfassen und „Weniger davon“ wie in starter, dazu die Glocke auf Start (README, „Push“). Abweichend: Gelesen ist ein Zeitpunkt pro Konto (`inbox_seen_at`) statt ein Zustand pro Meldung, und „erst im Web, dann aufs Handy“ gilt nur für Pushes, die auf das Ende der Ruhezeit warten. Eine Verzögerung jedes Pushes würde „Freund isst gerade“ entwerten. Das Gerät meldet nur die Zeitzone, keine Sprache, weil die App nur Deutsch kann. Die Kappung bleibt bei höchstens einem Push alle 3 Stunden pro Freund, Robin hat keine wählbare Häufigkeit gewollt (Variante 1).
- CLI in Dart unter `cli/` statt mit Bun in `apps/cli`, weil Server und Modelle hier Dart sind. Nur Deutsch wie die App, und ohne ALTCHA, weil `/auth/login` hier keins verlangt.
- Kein ALTCHA vor Login-Mails (starter 36e9d73, Robins Entscheidung vom 25.10.2026): Als Pflicht würde es ausgelieferte Builds bis zum Update aussperren, und `/auth/login` mailt ohnehin nur an bestehende Konten und die Allowlist. Gegen Missbrauch reichen das Stundenlimit pro Adresse (`maxLoginRequestsPerHour`) und die Limits pro IP bei der Prüfung von Code und Link.
