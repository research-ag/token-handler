import Error "mo:core/Error";
import Runtime "mo:core/Runtime";

/// A canister whose calls can fail in different ways, see classify.replica.test.mo.
actor class Callee() {
  /// Does nothing.
  public func ok() : async () {};
  /// Traps with the given text.
  public func trap(text : Text) : async () { Runtime.trap(text) };
  /// Rejects the call with the given text.
  public func reject(text : Text) : async () { throw Error.reject(text) };
  /// Returns after `f` has returned. The canister cannot stop before that.
  public func waitFor(f : shared () -> async ()) : async () { await f() };
};
