{
    @storageRestrictions(initializes: _urls)
    init(initialValue) {
      _urls = initialValue
    }
    get {
      access(keyPath: \.urls)
      return _urls
    }
    set {
      guard shouldNotifyObservers(_urls, newValue) else {
        _urls = newValue
        return
      }
      withMutation(keyPath: \.urls) {
        _urls = newValue
      }
    }
    _modify {
      access(keyPath: \.urls)
      _$observationRegistrar.willSet(self, keyPath: \.urls)
      defer {
          _$observationRegistrar.didSet(self, keyPath: \.urls)
      }
      yield &_urls
    }
}

// original-source-range: /Users/Shared/Projects/photodigger/PhotoDigger/Core/FileAccessStore.swift:86:40-86:45
