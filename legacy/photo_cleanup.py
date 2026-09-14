#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time
from collections import defaultdict
from pathlib import Path

IMAGE_EXTENSIONS = {".heic", ".heif", ".jpg", ".jpeg"}
MOVIE_EXTENSION = ".mov"
HASH_CHUNK_SIZE = 4 * 1024 * 1024  # 4 MiB
DATABASE_NAME = ".photo_cleanup.sqlite3"
REVIEW_DIRECTORY_NAME = "photo_cleanup_review"
THUMB_DIRECTORY_NAME = ".@__thumb"


def yes(answer: str) -> bool:
    return answer.strip().lower() in {"s", "si", "sì", "y", "yes"}


def human_size(size: int) -> str:
    value = float(size)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024 or unit == "TiB":
            return f"{value:.1f} {unit}"
        value /= 1024
    return f"{size} B"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(HASH_CHUNK_SIZE):
            digest.update(chunk)
    return digest.hexdigest()


def should_ignore_path(
    path: Path,
    root: Path,
    excluded_dirs,
    database_path: Path,
) -> bool:
    """Restituisce True per file e alberi gestiti o non desiderati."""
    path = Path(path)
    database_path = Path(database_path)

    if path.name.startswith("._"):
        return True

    if THUMB_DIRECTORY_NAME in path.parts:
        return True

    database_names = {
        database_path.name,
        database_path.name + "-wal",
        database_path.name + "-shm",
        database_path.name + "-journal",
    }
    if path.parent == database_path.parent and path.name in database_names:
        return True

    return any(is_inside(path, Path(directory)) for directory in excluded_dirs)


class HashIndex:
    """Indice persistente dei file e degli SHA-256 già calcolati."""

    def __init__(self, database_path: Path, root: Path):
        self.database_path = Path(database_path)
        self.root = Path(root)
        self.connection = sqlite3.connect(self.database_path)
        self.connection.execute("PRAGMA journal_mode=WAL")
        self.connection.execute("PRAGMA foreign_keys=ON")
        self._create_schema()

    def _create_schema(self):
        self.connection.executescript(
            """
            CREATE TABLE IF NOT EXISTS files (
                current_path TEXT PRIMARY KEY,
                original_path TEXT NOT NULL,
                quarantine_path TEXT,
                size INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL,
                sha256 TEXT NOT NULL,
                last_seen INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS files_sha256_idx ON files(sha256);
            CREATE TABLE IF NOT EXISTS quarantine_directories (
                quarantine_directory TEXT PRIMARY KEY,
                original_parent TEXT NOT NULL UNIQUE
            );
            """
        )
        self.connection.commit()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        if exc_type is None:
            self.connection.commit()
        else:
            self.connection.rollback()
        self.connection.close()

    def hash_file(self, path: Path) -> str:
        path = Path(path)
        stat = path.stat()
        path_text = str(path)
        row = self.connection.execute(
            "SELECT size, mtime_ns, sha256 FROM files WHERE current_path = ?",
            (path_text,),
        ).fetchone()

        if row and row[0] == stat.st_size and row[1] == stat.st_mtime_ns:
            digest = row[2]
        else:
            digest = sha256_file(path)

        self.connection.execute(
            """
            INSERT INTO files (
                current_path, original_path, quarantine_path,
                size, mtime_ns, sha256, last_seen
            ) VALUES (?, ?, NULL, ?, ?, ?, ?)
            ON CONFLICT(current_path) DO UPDATE SET
                size = excluded.size,
                mtime_ns = excluded.mtime_ns,
                sha256 = excluded.sha256,
                last_seen = excluded.last_seen
            """,
            (
                path_text,
                path_text,
                stat.st_size,
                stat.st_mtime_ns,
                digest,
                time.time_ns(),
            ),
        )
        return digest

    def prune_missing(self):
        rows = self.connection.execute("SELECT current_path FROM files").fetchall()
        missing = [(path,) for (path,) in rows if not Path(path).exists()]
        self.connection.executemany(
            "DELETE FROM files WHERE current_path = ?",
            missing,
        )
        self.connection.commit()

    def quarantine_directory(self, original_parent: Path, sanitized: str) -> str:
        original_text = str(Path(original_parent))
        existing = self.connection.execute(
            "SELECT quarantine_directory FROM quarantine_directories "
            "WHERE original_parent = ?",
            (original_text,),
        ).fetchone()
        if existing:
            return existing[0]

        candidate = sanitized
        occupied = self.connection.execute(
            "SELECT original_parent FROM quarantine_directories "
            "WHERE quarantine_directory = ?",
            (candidate,),
        ).fetchone()
        if occupied and occupied[0] != original_text:
            suffix = hashlib.sha256(original_text.encode("utf-8")).hexdigest()[:8]
            candidate = f"{sanitized}-{suffix}"

        self.connection.execute(
            "INSERT INTO quarantine_directories "
            "(quarantine_directory, original_parent) VALUES (?, ?)",
            (candidate, original_text),
        )
        return candidate

    def record_move(self, source: Path, destination: Path, digest: str):
        source_text = str(source)
        destination_text = str(destination)
        row = self.connection.execute(
            "SELECT original_path FROM files WHERE current_path = ?",
            (source_text,),
        ).fetchone()
        original_path = row[0] if row else source_text
        stat = destination.stat()

        self.connection.execute(
            "DELETE FROM files WHERE current_path = ?",
            (source_text,),
        )
        self.connection.execute(
            """
            INSERT OR REPLACE INTO files (
                current_path, original_path, quarantine_path,
                size, mtime_ns, sha256, last_seen
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            (
                destination_text,
                original_path,
                destination_text,
                stat.st_size,
                stat.st_mtime_ns,
                digest,
                time.time_ns(),
            ),
        )


def file_age(path: Path) -> int:
    """Data di nascita se disponibile, altrimenti ultima modifica."""
    stat = Path(path).stat()
    birthtime = getattr(stat, "st_birthtime", None)
    if birthtime is not None:
        return int(birthtime * 1_000_000_000)
    return stat.st_mtime_ns


def sanitized_relative_parent(path: Path, root: Path) -> str:
    relative_parent = Path(path).parent.relative_to(root)
    if relative_parent == Path("."):
        return "_root"
    sanitized = str(relative_parent).replace("/", "").replace(" ", "")
    return sanitized or "_root"


def quarantine_same_directory_duplicates(
    groups,
    root: Path,
    review_dir: Path,
    index: HashIndex,
    execute: bool,
):
    """Sposta senza prompt le copie extra che condividono la directory."""
    remaining_groups = []
    planned_moves = []

    for digest, group in groups:
        by_parent = defaultdict(list)
        for path in group:
            if path.exists():
                by_parent[path.parent].append(path)

        survivors = []
        for parent, files in by_parent.items():
            ordered = sorted(files, key=lambda path: (file_age(path), str(path).lower()))
            survivors.append(ordered[0])

            sanitized = sanitized_relative_parent(ordered[0], root)
            quarantine_subdir = index.quarantine_directory(parent, sanitized)

            for source in ordered[1:]:
                destination_dir = review_dir / quarantine_subdir
                destination = unique_destination(destination_dir, source.name)
                planned_moves.append((source, destination))

                action = "MOVE" if execute else "[DRY-RUN] MOVE"
                print(f"{action}: {source}")
                print(f"   -> {destination}")

                if execute:
                    destination_dir.mkdir(parents=True, exist_ok=True)
                    # Ricalcola dopo mkdir per gestire collisioni create nel frattempo.
                    destination = unique_destination(destination_dir, source.name)
                    planned_moves[-1] = (source, destination)
                    shutil.move(str(source), str(destination))
                    index.record_move(source, destination, digest)

        if len(survivors) > 1:
            survivors.sort(key=lambda path: str(path).lower())
            remaining_groups.append((digest, survivors))

    return remaining_groups, planned_moves


def require_exiftool():
    if shutil.which("exiftool") is None:
        print(
            "ERRORE: exiftool non trovato.\n"
            "Su Debian/Ubuntu installalo con:\n"
            "  sudo apt install libimage-exiftool-perl",
            file=sys.stderr,
        )
        sys.exit(2)


def exif_content_identifier(path: Path) -> str | None:
    """
    Restituisce l'Apple ContentIdentifier, se presente.

    ExifTool espone questo metadato nei file appartenenti a una Live Photo.
    """
    try:
        result = subprocess.run(
            ["exiftool", "-j", "-ContentIdentifier", str(path)],
            capture_output=True,
            text=True,
            check=False,
            timeout=30,
        )
    except (OSError, subprocess.SubprocessError):
        return None

    if result.returncode != 0 or not result.stdout.strip():
        return None

    try:
        data = json.loads(result.stdout)
    except json.JSONDecodeError:
        return None

    if not data:
        return None

    value = data[0].get("ContentIdentifier")
    if value is None:
        return None

    value = str(value).strip()
    return value or None


def is_inside(path: Path, directory: Path) -> bool:
    try:
        path.relative_to(directory)
        return True
    except ValueError:
        return False


def unique_destination(directory: Path, filename: str) -> Path:
    """
    Non sovrascrive mai un file già presente.
    """
    destination = directory / filename
    if not destination.exists():
        return destination

    source = Path(filename)
    counter = 1

    while True:
        candidate = directory / f"{source.stem}_{counter}{source.suffix}"
        if not candidate.exists():
            return candidate
        counter += 1


def scan_live_photos(
    root: Path,
    livephoto_dir: Path,
    review_dir: Path,
    database_path: Path,
    basename_fallback: bool,
):
    """
    Cerca MOV che appartengono a Live Photo.

    Metodo principale:
      - stesso ContentIdentifier Apple tra immagine e MOV.

    Fallback opzionale:
      - stessa directory + stesso basename, ad esempio:
        IMG_1234.HEIC + IMG_1234.MOV
    """
    print("\n=== RICERCA LIVE PHOTO ===")

    images_by_dir_and_stem = defaultdict(list)
    images = []

    for path in root.rglob("*"):
        if not path.is_file() or should_ignore_path(
            path,
            root=root,
            excluded_dirs=(livephoto_dir, review_dir),
            database_path=database_path,
        ):
            continue

        if path.suffix.lower() in IMAGE_EXTENSIONS:
            images.append(path)
            images_by_dir_and_stem[(path.parent, path.stem.lower())].append(path)

    # Calcolo gli identifier delle immagini una volta sola.
    images_by_identifier = defaultdict(list)

    print(f"Analisi metadata di {len(images)} immagini...")
    for index, image in enumerate(images, 1):
        identifier = exif_content_identifier(image)
        if identifier:
            images_by_identifier[identifier].append(image)

        if index % 100 == 0 or index == len(images):
            print(f"\r  immagini: {index}/{len(images)}", end="", flush=True)

    if images:
        print()

    movies = []
    for path in root.rglob("*"):
        if (
            path.is_file()
            and not should_ignore_path(
                path,
                root=root,
                excluded_dirs=(livephoto_dir, review_dir),
                database_path=database_path,
            )
            and path.suffix.lower() == MOVIE_EXTENSION
        ):
            movies.append(path)

    live_photos = []

    print(f"Analisi metadata di {len(movies)} MOV...")
    for index, movie in enumerate(movies, 1):
        movie_identifier = exif_content_identifier(movie)
        matched_image = None
        method = None

        if movie_identifier and movie_identifier in images_by_identifier:
            matched_image = images_by_identifier[movie_identifier][0]
            method = "ContentIdentifier"
        elif basename_fallback:
            candidates = images_by_dir_and_stem.get(
                (movie.parent, movie.stem.lower()), []
            )
            if candidates:
                matched_image = candidates[0]
                method = "basename"

        if matched_image is not None:
            live_photos.append((matched_image, movie, method))

        if index % 50 == 0 or index == len(movies):
            print(f"\r  MOV: {index}/{len(movies)}", end="", flush=True)

    if movies:
        print()

    return live_photos


def move_livephoto_movies(
    root: Path,
    livephoto_dir: Path,
    live_photos,
    execute: bool,
):
    if not live_photos:
        print("Nessuna Live Photo trovata.")
        return

    print(f"\nTrovate {len(live_photos)} Live Photo:\n")

    for image, movie, method in live_photos:
        print(f"FOTO  : {image}")
        print(f"MOV   : {movie}")
        print(f"Match : {method}")
        print()

    if not execute:
        print(
            "[DRY-RUN] Nessun file spostato.\n"
            f"I MOV finirebbero in: {livephoto_dir}"
        )
        return

    answer = input(
        f"Spostare SOLO questi {len(live_photos)} MOV in\n"
        f"{livephoto_dir}\n"
        f"lasciando le foto dove sono? [s/N] "
    )

    if not yes(answer):
        print("Spostamento Live Photo annullato.")
        return

    livephoto_dir.mkdir(parents=True, exist_ok=True)

    for _image, movie, _method in live_photos:
        if not movie.exists():
            continue

        destination = unique_destination(livephoto_dir, movie.name)

        print(f"MOVE: {movie}")
        print(f"   -> {destination}")

        shutil.move(str(movie), str(destination))


def find_duplicate_groups(
    root: Path,
    livephoto_dir: Path,
    review_dir: Path,
    database_path: Path,
    index: HashIndex,
):
    """
    Indicizza tutti i file ammessi e trova duplicati per SHA-256.
    """
    print("\n=== RICERCA DUPLICATI ===")

    files = []

    for path in root.rglob("*"):
        if not path.is_file() or should_ignore_path(
            path,
            root=root,
            excluded_dirs=(livephoto_dir, review_dir),
            database_path=database_path,
        ):
            continue

        try:
            size = path.stat().st_size
        except OSError as exc:
            print(f"Impossibile leggere {path}: {exc}")
            continue

        # Non deduplichiamo automaticamente file vuoti.
        if size == 0:
            continue

        files.append(path)

    print(f"File da indicizzare con SHA-256: {len(files)}")

    by_hash = defaultdict(list)
    for current, path in enumerate(files, 1):
        try:
            digest = index.hash_file(path)
        except OSError as exc:
            print(f"\nErrore hash {path}: {exc}")
            continue

        by_hash[digest].append(path)
        print(
            f"\rHash: {current}/{len(files)}  {path.name[:50]:50}",
            end="",
            flush=True,
        )

    if files:
        print()

    index.prune_missing()
    groups = [(digest, group) for digest, group in by_hash.items() if len(group) > 1]

    # Gruppi più grandi prima, poi ordinamento stabile per path.
    for _digest, group in groups:
        group.sort(key=lambda p: str(p).lower())

    groups.sort(key=lambda item: (-len(item[1]), str(item[1][0]).lower()))
    return groups


def resolve_duplicate_group(group, group_number: int, group_total: int, execute: bool):
    files = [path for path in group if path.exists()]
    if len(files) < 2:
        return

    size = files[0].stat().st_size

    print("\n" + "=" * 80)
    print(
        f"GRUPPO {group_number}/{group_total} - "
        f"{len(files)} COPIE IDENTICHE - {human_size(size)}"
    )
    print("=" * 80)

    for index, path in enumerate(files, 1):
        print(f"[{index}] {path}")

    if not execute:
        print("\n[DRY-RUN] Nessun file verrà cancellato.")
        return

    while True:
        answer = input(
            f"\nQuale copia vuoi CONSERVARE? [1-{len(files)}] "
            "(s=salta, q=esci): "
        ).strip().lower()

        if answer == "s":
            print("Gruppo saltato.")
            return

        if answer == "q":
            print("Interrotto dall'utente.")
            sys.exit(0)

        try:
            keep_index = int(answer) - 1
        except ValueError:
            print("Scelta non valida.")
            continue

        if not 0 <= keep_index < len(files):
            print("Scelta non valida.")
            continue

        keep = files[keep_index]
        delete = [path for i, path in enumerate(files) if i != keep_index]

        print(f"\nCONSERVO:\n  {keep}")
        print("\nCANCELLO:")
        for path in delete:
            print(f"  {path}")

        confirmation = input(
            f"\nConfermi la cancellazione permanente di "
            f"{len(delete)} file? [s/N] "
        )

        if not yes(confirmation):
            print("Cancellazione annullata. Scegli di nuovo oppure salta.")
            continue

        for path in delete:
            try:
                path.unlink()
                print(f"DELETE: {path}")
            except OSError as exc:
                print(f"ERRORE cancellando {path}: {exc}")

        # Verifica che nel gruppo sia rimasta una sola copia esistente.
        survivors = [path for path in files if path.exists()]

        if len(survivors) == 1:
            print(f"\nRimane una sola copia:\n  {survivors[0]}")
            return

        if not survivors:
            print("\nATTENZIONE: non risulta più alcuna copia.")
            return

        # Se qualche unlink è fallito, itera sui superstiti.
        print(
            f"\nSono ancora presenti {len(survivors)} copie; "
            "ripeto la scelta."
        )
        files = survivors


def resolve_duplicates(groups, execute: bool):
    if not groups:
        print("Nessun duplicato trovato.")
        return

    duplicate_files = sum(len(group) for group in groups)
    removable = sum(len(group) - 1 for group in groups)
    recoverable_bytes = sum(
        (len(group) - 1) * group[0].stat().st_size
        for group in groups
        if group and group[0].exists()
    )

    print(
        f"\nTrovati {len(groups)} gruppi di duplicati.\n"
        f"File coinvolti     : {duplicate_files}\n"
        f"Copie eliminabili  : {removable}\n"
        f"Spazio recuperabile: {human_size(recoverable_bytes)}"
    )

    for number, group in enumerate(groups, 1):
        resolve_duplicate_group(
            group,
            group_number=number,
            group_total=len(groups),
            execute=execute,
        )


def main():
    parser = argparse.ArgumentParser(
        description=(
            "Sposta i MOV delle Apple Live Photo in livephoto/ "
            "e gestisce i duplicati con indice SQLite e area di revisione."
        )
    )

    parser.add_argument(
        "directory",
        nargs="?",
        default=".",
        help="Root da analizzare (default: directory corrente)",
    )

    parser.add_argument(
        "--execute",
        action="store_true",
        help=(
            "Abilita realmente spostamenti e cancellazioni. "
            "Senza questa opzione lo script è in dry-run."
        ),
    )

    parser.add_argument(
        "--basename-fallback",
        action="store_true",
        help=(
            "Se mancano i metadata Apple, considera Live Photo anche "
            "IMG_1234.HEIC/JPG + IMG_1234.MOV nella stessa directory. "
            "Più permissivo: usalo solo se necessario."
        ),
    )

    parser.add_argument(
        "--no-livephoto",
        action="store_true",
        help="Salta la gestione delle Live Photo.",
    )

    parser.add_argument(
        "--no-duplicates",
        action="store_true",
        help="Salta la ricerca dei duplicati.",
    )

    args = parser.parse_args()

    root = Path(args.directory).expanduser().resolve()

    if not root.is_dir():
        print(f"Directory non valida: {root}", file=sys.stderr)
        sys.exit(1)

    livephoto_dir = root / "livephoto"
    review_dir = root / REVIEW_DIRECTORY_NAME
    database_path = root / DATABASE_NAME

    print(f"Root       : {root}")
    print(f"Live Photo : {livephoto_dir}")
    print(f"Revisione  : {review_dir}")
    print(f"Database   : {database_path}")
    print(f"Modalità   : {'EXECUTE' if args.execute else 'DRY-RUN'}")

    if not args.no_livephoto:
        require_exiftool()

        live_photos = scan_live_photos(
            root=root,
            livephoto_dir=livephoto_dir,
            review_dir=review_dir,
            database_path=database_path,
            basename_fallback=args.basename_fallback,
        )

        move_livephoto_movies(
            root=root,
            livephoto_dir=livephoto_dir,
            live_photos=live_photos,
            execute=args.execute,
        )

    if not args.no_duplicates:
        with HashIndex(database_path, root) as index:
            duplicate_groups = find_duplicate_groups(
                root=root,
                livephoto_dir=livephoto_dir,
                review_dir=review_dir,
                database_path=database_path,
                index=index,
            )

            remaining_groups, planned_moves = (
                quarantine_same_directory_duplicates(
                    duplicate_groups,
                    root=root,
                    review_dir=review_dir,
                    index=index,
                    execute=args.execute,
                )
            )

            if planned_moves:
                verb = "Spostati" if args.execute else "Da spostare"
                print(
                    f"\n{verb} in {REVIEW_DIRECTORY_NAME}: "
                    f"{len(planned_moves)} file"
                )

            resolve_duplicates(
                [group for _digest, group in remaining_groups],
                execute=args.execute,
            )
            index.prune_missing()

    print("\nOperazione completata.")


if __name__ == "__main__":
    main()
