// Random interleavings against a ledger with real balances. After each batch the books must match the ledger.
import Principal "mo:core/Principal";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import List "mo:core/List";
import TokenHandler "../src";
import Sim "util/sim_ledger";
import Util "util/common";

let own = Principal.fromBlob("");
let names : [Principal] = [Principal.fromBlob("1"), Principal.fromBlob("2"), Principal.fromBlob("3"), Principal.fromBlob("4"), Principal.fromBlob("5")];
let whale = Principal.fromBlob("W");
let ext = { owner = Principal.fromBlob("o"); subaccount = null : ?Blob };
var x = 12345;
func rnd(n : Nat) : Nat {
  x := (x * 1103515245 + 12345) % 2147483648;
  (x / 65536) % n;
};
var ops = 0;
var oks = 0;
for (round in Nat.range(0, 150)) {
  x := round * 7919 + 1;
  let l = Sim.Sim(own, rnd(6));
  l.openAllowance := true;
  let (h, ctx, j, _) = Util.createHandler(l, rnd(2) == 0);
  l.mint(ext, 100_000_000);
  ignore await* h.depositFromAllowance(whale, ext, 0, null, ctx);
  ignore await* h.depositFromAllowance(whale, ext, 1_000_000, null, ctx);
  for (_ in Nat.range(0, 25)) {
    let fs = List.empty<async ()>();
    for (_ in Nat.range(0, 1 + rnd(6))) {
      ops += 1;
      let p = names[rnd(5)];
      let a = rnd(60);
      let ef : ?Nat = if (rnd(4) == 0) ?rnd(9) else null;
      switch (rnd(11)) {
        case 0 l.mint(l.dep(p), a);
        case 1 { l.feeNow := rnd(15) };
        case 2 fs.add(async { ignore await* h.fetchFee(ctx) });
        case 3 h.setSurcharge(rnd(8), ctx);
        case 4 fs.add(async { l.mint(l.dep(p), a); ignore await* h.notify(p, ctx) });
        case 5 fs.add(async { await* h.trigger(1 + a % 4, ctx) });
        case 6 fs.add(async { switch (await* h.withdrawFromCredit(p, ext, a, ef, ctx)) { case (#ok _) oks += 1; case _ {} } });
        case 7 fs.add(async { ignore await* h.depositFromAllowance(p, ext, a, ef, ctx) });
        case 8 fs.add(async { ignore await* h.withdrawFromCredit(p, l.minting, a, null, ctx) });
        case 9 fs.add(async { switch (await* h.depositFromAllowance(p, l.dep(p), a, null, ctx)) { case (#ok _) assert false; case _ {} } });
        case _ {
          ignore h.debitUser(p, a, ctx);
          fs.add(async { ignore await* h.withdrawFromPool(ext, a / 2, ef, ctx) });
          ignore h.creditUser(p, a / 3, ctx);
        };
      };
      if (rnd(3) == 0) await async {};
    };
    for (f in fs.values()) await f;
    for (_ in Nat.range(0, 12)) await async {};
    // quiescent: books match the real ledger
    let s = h.state();
    assert ctx.assertInvariant() and not h.isFrozen();
    if (l.get(l.main()) != s.balance.consolidated) Runtime.trap(debug_show (round, l.get(l.main()), s));
    var tracked = 0;
    var cr = h.userCredit(whale);
    var q = 0;
    for (p in names.values()) {
      let ?d = h.trackedDeposit(p) else Runtime.trap("locked");
      assert d <= l.get(l.dep(p));
      tracked += d;
      cr += h.userCredit(p);
      if (d > 0) q += 1;
    };
    assert tracked == s.balance.deposited and q == s.users.queued and s.users.locked == 0 and s.balance.underway == 0;
    assert s.feeManager.outstandingFees == q * s.feeManager.ledger;
    assert cr + h.handlerCredit() == s.credit.total and s.withdrawalManager.lockedFunds == 0;
  };
  ignore j;
};
assert ops > 10_000 and oks > 100; // enough activity
