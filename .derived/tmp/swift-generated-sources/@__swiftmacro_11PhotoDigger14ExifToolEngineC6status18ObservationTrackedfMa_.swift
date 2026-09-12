{
    @storageRestrictions(initializes: _status)
    init(initialValue) {
      _status = initialValue
    }
    get {
      access(keyPath: \.status)
      return _status
    }
    set {
      guard shouldNotifyObservers(_status, newValue) else {
        _status = newValue
        return
      }
      withMutation(keyPath: \.status) {
        _status = newValue
      }
    }
    _modify {
      access(keyPath: \.status)
      _$observationRegistrar.willSet(self, keyPath: \.status)
      defer {
          _$observationRegistrar.didSet(self, keyPath: \.status)
      }
      yield &_status
    }
}

// original-source-range: /Users/Shared/Projects/photodigger/PhotoDigger/Core/ExifToolEngine.swift:204:45-204:45
