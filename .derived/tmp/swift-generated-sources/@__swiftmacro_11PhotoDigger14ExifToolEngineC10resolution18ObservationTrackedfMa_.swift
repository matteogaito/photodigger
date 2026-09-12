{
    @storageRestrictions(initializes: _resolution)
    init(initialValue) {
      _resolution = initialValue
    }
    get {
      access(keyPath: \.resolution)
      return _resolution
    }
    set {
      guard shouldNotifyObservers(_resolution, newValue) else {
        _resolution = newValue
        return
      }
      withMutation(keyPath: \.resolution) {
        _resolution = newValue
      }
    }
    _modify {
      access(keyPath: \.resolution)
      _$observationRegistrar.willSet(self, keyPath: \.resolution)
      defer {
          _$observationRegistrar.didSet(self, keyPath: \.resolution)
      }
      yield &_resolution
    }
}

// original-source-range: /Users/Shared/Projects/photodigger/PhotoDigger/Core/ExifToolEngine.swift:203:52-203:52
