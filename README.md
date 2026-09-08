# photodigger
A complex script to manage better your photos

## PhotoDigger (macOS app)

### Metadata engine (ExifTool)

The app resolves its ExifTool executable in the **Motore metadata** section of
Settings:

- **Bundled (default):** a complete exiftool executable payload from the app
  resources, when present.
- **External:** an executable file the user selects once; the app keeps a
  security-scoped bookmark to it and validates it with `-ver` before use.
- System/PATH lookup is intentionally **not** used: the app never depends on
  anything installed on the user's machine.

Active status shows the executable path and its `-ver` version; unavailable
states show a reason (payload missing, no external selection, failed
validation).

#### Limitation: no bundled payload in this build

A redistributable exiftool payload is not currently shipped in the app bundle
(the standalone exiftool distribution must be reviewed and packaged before it
can be included). While the payload is absent, the bundled mode reports
**"Payload bundled non disponibile"**; the user must choose an external
executable (Motore metadata → Esecutibile esterno) to run metadata operations.
The sandbox entitlement
`com.apple.security.temporary-exception.files.user-selected.executable` is
already configured for that path.
