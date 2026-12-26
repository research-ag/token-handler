import Example "../icrc84";

/// Another principal than the admin.
actor class Stranger(service : Example.Example) {
  /// Tries to register a token.
  public func registerToken(token : Principal) : async () {
    ignore await service.registerToken(token);
  };
  /// Tries to unfreeze a handler.
  public func unfreeze(token : Principal) : async () {
    ignore await service.unfreeze(token);
  };
  /// Tries to read the events.
  public func events() : async () { ignore await service.events(0) };
};
