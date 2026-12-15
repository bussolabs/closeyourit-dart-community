# Scrubbing contract v1

Esempi condivisi della pulizia dei dati personali: per ogni nome di campo se il suo valore va
nascosto, per ogni testo libero il risultato atteso dopo la pulizia. Ogni SDK CloseYourIt li prova
sulla propria pulizia; un risultato diverso fa fallire i suoi controlli.

## Fonte canonica

I risultati attesi sono quelli del backend, che è l'autorità sui dati personali:
`closeyourit-rails`, `app/services/ingest/pii_scrubbing.rb` (`sensitive_name?` per i nomi di campo,
`scrub_message` per i testi). I testi vengono da `spec/services/ingest/pii_scrubbing_spec.rb`, dove
il backend li prova già con lo stesso risultato; i pochi casi in più seguono le stesse regole. Il
commit letto è in `../LOCK.json`.

Il contratto è nato in `closeyourit-dart` (CYDA-35) perché `closeyourit-docs`, dove vivono gli altri
contratti, non era disponibile. Quando `closeyourit-docs` lo recepisce, `LOCK.json` va ri-puntato lì
(stesso schema del contratto `ingest`) senza cambiare i file qui sotto.

## Cosa copre

- `fixtures/keys.json` — nomi di campo dei dati strutturati (dati extra, attributi, contesti) e se
  il loro valore diventa `[FILTERED]`. I termini lunghi come `token` valgono anche dentro un nome.
  Le parole brevi come `pin`, `pan`, `auth` e `otp` contano ai confini di parola, inclusi numeri e
  cambi di maiuscole. `span_id`, `mapping`, `author` e `shipping` restano leggibili. Le forme
  compatte comuni come `userpin` e `cardnumber` restano protette.
- `fixtures/messages.json` — testi liberi (messaggi d'errore e di log) e il testo atteso. Si nasconde
  **il valore**, il nome del campo resta leggibile: `password=hunter2` diventa
  `password=[FILTERED]`, `Authorization: Bearer …` diventa `Authorization: [FILTERED]`, un indirizzo
  email nel testo diventa `[FILTERED]`.

## Cosa non copre

- Gli indirizzi web nei campi strutturati (`url`, `href`, `referer`…): il backend ne toglie la query,
  gli SDK la trattano ciascuno a modo suo. Restano fuori finché non c'è una regola comune.
- Le intestazioni HTTP come dato strutturato e le regole del canale prestazioni.

## Regola per gli SDK

Su ogni esempio elencato il risultato deve essere **identico**. Su testi non elencati un SDK può
nascondere di più del backend (per esempio una credenziale citata in prosa, `rejected with Bearer
…`), mai di meno: una protezione in più non è una differenza da tollerare, è un'aggiunta dichiarata
nei test dell'SDK.

## Aggiornare il contratto

`SHA256SUMS` contiene l'impronta di ogni file di questa cartella; `../LOCK.json` contiene l'impronta
di `SHA256SUMS`. Per cambiare un esempio bisogna cambiare il file, rigenerare le impronte dalla
cartella `v1`:

```sh
sha256sum ./README.md ./fixtures/keys.json ./fixtures/messages.json ./manifest.json > SHA256SUMS
sha256sum SHA256SUMS
```

aggiornare `sha256sums` in `../LOCK.json` e copiare la cartella identica negli altri repository.
Un esempio cambiato senza aggiornare le impronte fa fallire i controlli.

## Recognizable secrets in free text (CYRA-1142)

The files `secret_scrubbing_cases.json` and `secret_scrubbing_manifest.json`
are byte-for-byte copies from `spec/fixtures/ingest/` at the Rails revision
recorded in `recognizable_secrets` in `../LOCK.json`. Every case must produce
the exact same text after one and two passes. Inputs over 65,536 UTF-8 bytes
become `[FILTERED:scan_limit]` in full. Existing structured field rules still apply.
