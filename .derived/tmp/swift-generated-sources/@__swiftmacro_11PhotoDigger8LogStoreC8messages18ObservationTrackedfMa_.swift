{
    @storageRestrictions(initializes: _messages)
    init(initialValue) {
      _messages = initialValue
    }
    get {
      access(keyPath: \.messages)
      return _messages
    }
    set {
      guard shouldNotifyObservers(_messages, newValue) else {
        _messages = newValue
        return
      }
      withMutation(keyPath: \.messages) {
        _messages = newValue
      }
    }
    _modify {
      access(keyPath: \.messages)
      _$observationRegistrar.willSet(self, keyPath: \.messages)
      defer {
          _$observationRegistrar.didSet(self, keyPath: \.messages)
      }
      yield &_messages
    }
}

// original-source-range: /Users/Shared/Projects/photodigger/PhotoDigger/PhotoDiggerApp.swift:10:45-10:49
