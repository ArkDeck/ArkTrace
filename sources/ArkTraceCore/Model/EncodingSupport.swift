package extension KeyedEncodingContainer {
    /// Encodes `value` when present or an explicit JSON `null` when absent,
    /// preserving closed-shape machine contracts across modules.
    mutating func encodeNullable<T: Encodable>(
        _ value: T?,
        forKey key: Key
    ) throws {
        if let value {
            try encode(value, forKey: key)
        } else {
            try encodeNil(forKey: key)
        }
    }
}
