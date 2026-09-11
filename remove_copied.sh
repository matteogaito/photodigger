#!/bin/bash

# Ottieni la directory corrente
CARTELLA=$(pwd)

# Itera su tutti i file con estensione .copied nella directory corrente
for FILE in "$CARTELLA"/*.copied; do
    # Verifica che il file esista (gestisce il caso in cui non ci siano file)
    if [ -e "$FILE" ]; then
        # Rimuovi solo l'estensione aggiuntiva .copied
        NUOVO_FILE="${FILE%.copied}"
        mv -v "$FILE" "$NUOVO_FILE"
    fi
done

echo "Operazione completata."

