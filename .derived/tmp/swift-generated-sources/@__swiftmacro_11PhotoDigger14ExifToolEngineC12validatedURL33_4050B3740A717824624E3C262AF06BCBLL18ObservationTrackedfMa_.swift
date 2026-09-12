{
    @storageRestrictions(initializes: _validatedURL)
    init(initialValue) {
      _validatedURL = initialValue
    }
    get {
      access(keyPath: \.validatedURL)
      return _validatedURL
    }
    set {
      guard shouldNotifyObservers(_validatedURL, newValue) else {
        _validatedURL = newValue
        return
      }
      withMutation(keyPath: \.validatedURL) {
        _validatedURL = newValue
      }
    }
    _modify {
      access(keyPath: \.validatedURL)
      _$observationRegistrar.willSet(self, keyPath: \.validatedURL)
      defer {
          _$observationRegistrar.didSet(self, keyPath: \.validatedURL)
      }
      yield &_validatedURL
    }
}

// original-source-range: /Users/Shared/Projects/photodigger/PhotoDigger/Core/ExifToolEngine.swift:211:35-211:35
