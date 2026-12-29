import Debug "mo:core/Debug";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";

import TokenHandler "../../src";

/// Checks that the events of a handler agree with its state.
module {
  /// A logged event with its user.
  type Event = (Principal, TokenHandler.LogEvent);

  /// Rebuilds the books from the logged events alone, per user.
  ///
  /// An event is logged after its operation was booked, hence the events of concurrent operations
  /// can be in another order than the bookings. Values can be negative in between, only the result
  /// counts.
  public class Books() {
    /// An amount for each user.
    type Balances = Map.Map<Principal, Int>;

    /// Tracked deposits.
    let deposits : Balances = Map.empty();
    /// Credits.
    let credits : Balances = Map.empty();
    /// Credit that is reserved for withdrawals.
    let locked : Balances = Map.empty();
    /// Stands for the pool.
    let noPrincipal = Principal.fromBlob("");

    /// Sum of all consolidated amounts.
    var totalConsolidated = 0;
    /// Sum of all amounts drawn from allowances.
    var totalDrawn = 0;
    /// Sum of all withdrawn amounts, including ledger fees.
    var totalWithdrawn = 0;
    /// Credit in the pool.
    var pool : Int = 0;
    /// The handler pool plus the fees reserved for deposits. The log does not always tell how a fee
    /// change is split between the two, because the fee can change between a consolidation and its
    /// event.
    var handlerPoolAndFees : Int = 0;

    /// Adds `delta` to the balance of `p`.
    func change(map : Balances, p : Principal, delta : Int) {
      let old = switch (map.get(p)) {
        case (?n) n;
        case null 0;
      };
      map.add(p, old + delta);
    };

    /// Sum of all balances.
    func sum(map : Balances) : Int {
      var s : Int = 0;
      for (n in map.values()) s += n;
      s;
    };

    /// Books one event.
    public func apply((p, event) : Event) {
      switch event {
        case (#newDeposit {
          depositInc;
          creditInc;
          ledgerFee;
          surcharge;
        }) {
          change(deposits, p, depositInc);
          change(credits, p, creditInc);
          handlerPoolAndFees += ledgerFee + surcharge;
        };
        case (#depositInc value) {
          change(deposits, p, value);
          change(credits, p, value);
        };
        case (#consolidated {
          deducted;
          credited;
          fee;
        }) {
          assert deducted == credited + fee;
          change(deposits, p, -deducted);
          totalConsolidated += credited;
          handlerPoolAndFees -= fee;
        };
        case (#credited value) {
          pool -= value;
          change(credits, p, value);
        };
        case (#debited value) {
          pool += value;
          change(credits, p, -value);
        };
        case (#allowanceDrawn {
          amount;
          credited;
          surcharge;
        }) {
          assert amount == credited + surcharge;
          totalDrawn += amount;
          change(credits, p, credited);
          handlerPoolAndFees += surcharge;
        };
        case (#locked value) {
          change(locked, p, value);
          if (p == noPrincipal) pool -= value else change(credits, p, -value);
        };
        case (#withdraw {
          amount;
          withdrawn;
          surcharge;
        }) {
          assert amount == withdrawn + surcharge;
          change(locked, p, -amount);
          totalWithdrawn += withdrawn;
          handlerPoolAndFees += surcharge;
        };
        case (#feeUpdated _ or #surchargeUpdated _ or #transferSettled _ or #error _) {};
      };
    };

    /// Compares with the books of the handler.
    public func match(handler : TokenHandler.TokenHandler) : Bool {
      let s = handler.state();
      let fromEvents = {
        deposited = sum(deposits);
        totalConsolidated;
        totalDrawn;
        totalWithdrawn;
        lockedFunds = sum(locked);
        credits = sum(credits);
        pool;
        handlerPoolAndFees;
      };
      let fromHandler = {
        deposited = s.balance.deposited : Int;
        totalConsolidated = s.flow.consolidated;
        totalDrawn = handler.allowanceManager.totalCredited;
        totalWithdrawn = s.flow.withdrawn;
        lockedFunds = s.withdrawalManager.lockedFunds : Int;
        credits = s.credit.total - s.credit.pool : Int;
        pool = handler.poolCredit() : Int;
        handlerPoolAndFees = s.credit.pool + s.feeManager.outstandingFees : Int;
      };
      if (fromEvents != fromHandler) {
        Debug.print(
          "books from events: "
          # debug_show fromEvents
          # "\nbooks of handler: "
          # debug_show fromHandler
        );
        return false;
      };
      for ((p, credit) in credits.entries()) {
        if (handler.userCredit(p) != credit) {
          Debug.print(
            "credit from events: "
            # debug_show (p, credit)
            # ", from handler: "
            # debug_show handler.userCredit(p)
          );
          return false;
        };
      };
      for ((p, deposit) in deposits.entries()) {
        switch (handler.trackedDeposit(p)) {
          case (?d) if (d != deposit) {
            Debug.print(
              "deposit from events: " # debug_show (p, deposit) # ", from handler: " # debug_show d
            );
            return false;
          };
          case null {}; // locked
        };
      };
      for ((p, amount) in locked.entries()) {
        if (amount < 0) {
          Debug.print("more unlocked than locked: " # debug_show (p, amount));
          return false;
        };
      };
      true;
    };
  };

  /// Records the events of a handler.
  public class TestJournal(handler : TokenHandler.TokenHandler) {
    /// All events in the order in which they were logged.
    let events = List.empty<Event>();
    /// The books according to the checked events.
    let books : Books = Books();
    /// Number of events that are already part of `books`.
    var checked = 0;

    /// Log function for the context of the handler.
    public func log(p : Principal, e : TokenHandler.LogEvent) = events.add((p, e));

    /// The events that were logged since the last check.
    public func eventsSinceLastCheck() : [TokenHandler.LogEvent] {
      let res = List.empty<TokenHandler.LogEvent>();
      for (i in Nat.range(checked, events.size())) res.add(events.at(i).1);
      res.toArray();
    };

    /// The books that follow from the events must match the books of the handler.
    /// To be called when no operation is underway, or when it waits for the ledger.
    public func matchesBooks() : Bool {
      while (checked < events.size()) {
        books.apply(events.at(checked));
        checked += 1;
      };
      books.match(handler);
    };

    /// Checks that exactly `expected` was logged since the last call, and that the books match.
    /// Prints the difference if not.
    public func hasEvents(expected : [TokenHandler.LogEvent]) : Bool {
      let actual = eventsSinceLastCheck();
      if (actual != expected) {
        Debug.print(
          "expected events: " # debug_show expected # "\nactual events: " # debug_show actual
        );
        return false;
      };
      matchesBooks();
    };
  };
};
