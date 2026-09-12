/// A resolved executable that already passed validation with this engine
    /// instance; re-validating on every query would fork a process for
    /// nothing.

    @ObservationIgnored
private  var _validatedURL: URL?

// original-source-range: /Users/Shared/Projects/photodigger/PhotoDigger/Core/ExifToolEngine.swift:211:35-211:35
