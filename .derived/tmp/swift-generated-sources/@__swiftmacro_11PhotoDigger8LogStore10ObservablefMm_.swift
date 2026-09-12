@ObservationIgnored private let _$observationRegistrar = Observation.ObservationRegistrar()

internal nonisolated func access<$s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu_>(
  keyPath: KeyPath<LogStore, $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu_>
) {
  _$observationRegistrar.access(self, keyPath: keyPath)
}

internal nonisolated func withMutation<$s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu0_, $s11PhotoDigger8LogStore10ObservablefMm_14MutationResultfMu_>(
  keyPath: KeyPath<LogStore, $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu0_>,
  _ mutation: () throws -> $s11PhotoDigger8LogStore10ObservablefMm_14MutationResultfMu_
) rethrows -> $s11PhotoDigger8LogStore10ObservablefMm_14MutationResultfMu_ {
  try _$observationRegistrar.withMutation(of: self, keyPath: keyPath, mutation)
}

private nonisolated func shouldNotifyObservers<$s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu1_>(_ lhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu1_, _ rhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu1_) -> Bool {
    true
}

private nonisolated func shouldNotifyObservers<$s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu2_: Equatable>(_ lhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu2_, _ rhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu2_) -> Bool {
    lhs != rhs
}

private nonisolated func shouldNotifyObservers<$s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu3_: AnyObject>(_ lhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu3_, _ rhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu3_) -> Bool {
    lhs !== rhs
}

private nonisolated func shouldNotifyObservers<$s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu4_: Equatable & AnyObject>(_ lhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu4_, _ rhs: $s11PhotoDigger8LogStore10ObservablefMm_6MemberfMu4_) -> Bool {
    lhs != rhs
}

// original-source-range: /Users/Shared/Projects/photodigger/PhotoDigger/PhotoDiggerApp.swift:15:1-15:1
