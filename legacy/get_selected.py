import os
import shutil
import logging
import sys
import pathlib
import exiftool

logging.basicConfig(level=logging.DEBUG)

# Estensione dei file RAW da cercare
RAW_EXTENSIONS = ['.arw', '.nef', '.cr2', '.rw2']  # Puoi aggiungere altre estensioni RAW se necessario
JPEG_EXTENSION = '.jpg'  # Estensione dei file JPEG

# Directory da analizzare
directory = "/Volumes/PortableSSD/TO-EDIT/MatrimonioDavidLetizia2024/jpgs"
directory_path = pathlib.Path(directory)
to_edit_dir = pathlib.Path("/Users/matte/Pictures/TO-EDIT/MatrimonioDavidLetizia2024")
to_edit_jpeg_dir = to_edit_dir / "jpegs"

to_edit_dir.mkdir(parents=True, exist_ok=True)
to_edit_jpeg_dir.mkdir(parents=True, exist_ok=True)

for file_path in directory_path.rglob('*'):
    file_ext = (file_path.suffix).upper()

    logging.info("checking {}".format(file_path))

    with exiftool.ExifToolHelper() as et:
        try:
            exifs = et.get_metadata(file_path)
            exifs = exifs[0]
        except Exception as e:
            logging.info("Failed to get exif of {}, error: {}".format(file_path, e))
            continue

        if 'XMP:Label' in exifs.keys():
            if exifs['XMP:Label'] == 'Select':
                raw_path = file_path.parent.parent / file_path.stem
                raw_path = raw_path.with_suffix(".ARW")
                try:
                    shutil.copy(raw_path, to_edit_dir)
                    shutil.copy(file_path, to_edit_jpeg_dir)
                    logging.info("Files copied to {}".format(to_edit_dir))
                except Exception as e:
                    logging.error("Failed to copy with error: {}".format(e))

