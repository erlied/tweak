# PiPTok

Eine dylib für **TikTok** (Sideloading mit KSign, Feather, Esign …), damit
**Spotify** oder ein **Bild-in-Bild-Video (PiP)** weiterläuft, während du TikTok benutzt.

- TikTok unterbricht andere Apps nicht mehr: Spotify spielt weiter, PiP-Videos bleiben nicht stehen.
- Solange eine andere App Ton abspielt, ist **TikTok stumm**. Hört sie auf, kommt TikToks Ton zurück.
- Die dylib kommt **nur in TikTok**. Spotify, Safari, Chrome und Firefox bleiben normal aus dem App Store.
- Kein CydiaSubstrate oder ElleKit nötig.

## Installation (KSign)

1. Lade `PiPTok.dylib` herunter:
   **Actions** → neuester Lauf von „Build PiPTok“ → unten bei *Artifacts* `PiPTok-dylib`
   (das ist eine ZIP-Datei, darin liegt die dylib). Oder unter **Releases**, wenn es eins gibt.
2. In KSign die TikTok-IPA öffnen → **Tweaks / Inject** → `PiPTok.dylib` hinzufügen.
3. Signieren und installieren.
4. Beim Öffnen von TikTok erscheint kurz oben **„PiPTok aktiv“**. Dann ist die dylib geladen.

Getestet werden soll mit TikTok 48.1.0 (normal) und ASJTok 47.6.0.

## Testen

| Test | Erwartet |
| --- | --- |
| Spotify starten, dann TikTok öffnen | Spotify spielt weiter, TikTok stumm, oben „PiPTok: TikTok stumm“ |
| In TikTok Spotify über das Kontrollzentrum pausieren | Nach ca. 1 s „PiPTok: TikTok Ton an“, TikTok wieder hörbar |
| Video im Browser als PiP starten, dann TikTok öffnen | PiP-Video läuft weiter (mit Ton), TikTok stumm |
| TikTok ohne andere Wiedergabe | Alles normal |

Die kleinen Einblendungen oben sind nur zum Testen und können später abgeschaltet werden
(`PT_DEBUG_TOAST 0` in `Tweak.x`).

## Wie es funktioniert

1. **Audio-Session:** Alle `AVAudioSession`-Aufrufe von TikTok bekommen `MixWithOthers`
   (`SoloAmbient` wird zu `Ambient`, `DuckOthers` und Long-Form-Routing werden entfernt).
   So wird TikTok nie die „Haupt“-Audio-App und unterbricht niemanden.
2. **Erkennen:** Jede Sekunde (und bei Audio-Ereignissen von iOS) wird geprüft, ob eine andere App
   Ton abspielt (`isOtherAudioPlaying` / `secondaryAudioShouldBeSilencedHint`).
3. **Stumm schalten:** TikToks eigene Tonausgabe wird auf allen üblichen Wegen stumm geschaltet:
   `AVPlayer`, `AVSampleBufferAudioRenderer`, `AVAudioPlayer`, `AVAudioEngine`,
   `AudioQueue` und `AudioUnit`/RemoteIO (die C-Funktionen per [fishhook](https://github.com/facebook/fishhook)).
   TikTok selbst sieht weiterhin seine eigenen Werte, damit die Oberfläche nicht durcheinanderkommt.

## Selbst bauen (ohne Mac)

GitHub baut bei jedem Push automatisch. Lokal unter Linux:

```bash
THEOS=$HOME/theos ci/setup-theos.sh
```

```bash
THEOS=$HOME/theos make FINALPACKAGE=1
```

Die dylib liegt dann in `.theos/obj/PiPTok.dylib`.

## Lizenz

fishhook: © Facebook, BSD-Lizenz (siehe `fishhook/LICENSE`).
