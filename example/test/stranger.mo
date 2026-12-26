import Example "../icrc84";

/// Another principal than the admin.
actor class Stranger(service : Example.Example) {
  public func registerToken(token : Principal) : async () {
    ignore await service.registerToken(token);
  };
  public func unfreeze(token : Principal) : async () {
    ignore await service.unfreeze(token);
  };
  public func events() : async () { ignore await service.events(0) };
};
