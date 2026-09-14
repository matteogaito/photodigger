# PhotoDigger

App macOS (SwiftUI) che porta i workflow dei legacy script
`legacy/photodigger.py`, `legacy/get_selected.py` e
`legacy/remove_copied.sh` in un'unica interfaccia sandboxed,
con Anteprima → Conferma obbligatoria prima di qualsiasi modifica.

## Requisiti

- macOS 14 (Sonoma) o superiore
- Xcode 15 o superiore (progetto testato con Xcode 26, Swift 6)
- Nessuna dipendenza di sistema: l'app non richiede `exiftool` (né alcuno
  strumento) installato — vedi [Motore metadata](#motore-metadata-exiftool)

## Build ed esecuzione

Con Xcode: apri `PhotoDigger.xcodeproj` e premi Run (scheme `PhotoDigger`).

Da riga di comando:

```sh
# build Debug
make
# avvio
open .build/Build/Products/Debug/PhotoDigger.app

# test (XCTest + Swift Testing)
xcodebuild test -project PhotoDigger.xcodeproj -scheme PhotoDigger \
  -destination 'platform=macOS'
```

## Versioni precedenti

Le implementazioni Python e shell precedenti all'app SwiftUI sono conservate
in `legacy/` insieme ai relativi requisiti e file di esempio.

## Le sette lavorazioni

| Lavoro | Descrizione |
|---|---|
| **Importazione per data** | Importa i media organizzandoli per data di scatto (fonte data: EXIF, fallback data di sistema). |
| **Separazione Live Photo** | Separa le coppie Live Photo (JPEG + MOV con stesso stem) in cartelle distinte. |
| **Ricerca duplicati** | Individua file duplicati per contenuto, in sola lettura. |
| **Copy/mark** | Copia i file con rinomina secondo le regole del legacy script (RAW e JPEG in sotto-cartelle dedicate) e applica il marcatore. |
| **Correzione data EXIF** | Corregge la data EXIF usando una sorgente data alternativa (offset / valore fisso). |
| **Copia selezionati via XMP** | Porta di `get_selected.py`: legge `XMP:Label` (esatta uguaglianza con `"Select"`, mai sottostringa), individua il RAW nella **nonna** della cartella del JPEG con lo stesso stem (`.ARW`) e copia la coppia confermata — RAW in `selected/`, JPEG in `photos/`. |
| **Rimuovi .copied** | Porta di `remove_copied.sh`: nella cartella selezionata (solo livello diretto, nessun ricorsivo) rimuove **solo** il suffisso finale `.copied` (case-sensitive). |

## Sandbox e autorizzazione cartelle

L'app gira con app-sandbox abilitata: non vede il disco se non i punti che
l'utente autorizza esplicitamente.

- Ogni selezione di cartella (cartella origine, destinazione, esecutivo
  ExifTool) avviene con un pannello di apertura e viene salvata come
  **security-scoped bookmark**: all'avvio successivo l'autorizzazione viene
  ripristinata, e l'utente può rimpiazzarla o revocarla in qualsiasi momento.
- Le lavorazioni operano **solo** sulle cartelle autorizzate dal relativo
  slot; fuori da quegli scope non accedono a nessun altro file.

## Sicurezza: anteprima e conferma

Tutte le modifiche seguono lo stesso percorso (nessuna eccezione):

1. **Scansione in sola lettura**: la lavorazione analizza le cartelle
   autorizzate senza scrivere nulla.
2. **Anteprima**: ogni singolo file da modificare diventa una riga
   identificabile (es. `removecopied|<percorso>`, `selectedxmp|<percorso>`).
3. **Conferma esplicita**: l'utente conferma l'anteprima; la conferma è
   legata a un token derivato dalle riga esatte dell'anteprima. Un'anteprima
   cambiata, una conferma già usata o una riga non compresa nell'anteprima
   confermata → l'operazione viene rifiutata.
4. **Esecuzione per file**: ogni riga confermata viene eseguita separatamente
   con un pre-check finale (sorgente ancora presente? destinazione ancora
   libera?). Un errore fallisce **solo quella riga**; le altre proseguono.

Nessun file esistente viene mai sovrascritto: un conflitto di nome (file o
cartella) rifiuta la riga sia in pianificazione che all'esecuzione, e lo scan
di "Rimuovi .copied" elenca i conflitti trovati.

## Motore metadata (ExifTool)

Le lavorazioni che leggono/scrivono metadati usano ExifTool, risolto così:

- **Incluso nell'app (default)**: payload `exiftool` dai resource dell'app,
  se presente.
- **Esecutibile esterno**: file selezionato una volta dal pannello *Impostazioni →
  Motore metadata*; l'app conserva un security-scoped bookmark e lo
  **valida con `-ver`** prima dell'uso. Stato attivo (percorso + versione) o
  motivo di indisponibilità sempre visibile nel pannello.
- **Nessuna ricerca in sistema/PATH**: per scelta di progetto l'app non
  dipende da nulla di installato sulla macchina dell'utente; un eventuale
  exiftool di sistema non viene usato, né per l'esecuzione né come
  fallback di diagnostica.

Stato packaging/licenza: **il payload bundled non è ancora incluso** nella
distribuzione corrente (il pacchetto exiftool — Perl + librerie, licenza
GPLv3+ per la parte perl, con componente `Image::ExifTool` — va ancora
riveduto e impacchettato). Finché è assente, la modalità *incluso* segnala
**"Payload bundled non disponibile"** e vanno usate le lavorazioni senza
metadati oppure la modalità *esterno* con un esecutivo scelto
(l'entitlement `com.apple.security.temporary-exception.files.user-selected.executable`
è già configurato per permetterlo).

## Limitazione nota: HEIC non convertito

Nelle lavorazioni di import il file **HEIC viene mantenuto così com'è**,
senza conversione a JPEG: la conversione richiederebbe un passaggio
ImageIO/AFIConversions non incluso in questa versione. Il comportamento è
intenzionale e viene riportato per-file nei note di risultato
("HEIC mantenuto senza conversione").
