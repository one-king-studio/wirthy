unit Wirthy.AsyncOperators;
{ Operators: free functions ISubscribable<T> -> ISubscribable<U>, each lazily
  subscribing to its source when the result is subscribed.

  The surface is FREE FUNCTIONS, composed RxJS-style:
    Filter<Integer>(src, isEven)
    Pipe<Integer>(src, [FilterOp<Integer>(isEven), TakeOp<Integer>(3)])
  A curried factory (FilterOp) returns an IOperator<T> value; Pipe reduces a
  source over an array of them. Pipe is called ONCE with the whole array.

  FPC 3.3.1 constrains the ENCODING, not the signatures (verified by probe; see
  docs/features/Async_Core/FPC_Generics_Notes.md):
  - a free generic function is fine UNLESS its body builds an anonymous function
    capturing the type param, or it is forward-declared (both ICE);
  - a generic inside a generic is forbidden as a TYPE, so operators that would
    return ISubscribable<TArray<T>> / ISubscribable<TPair<T,U>> are re-expressed
    in projection/combiner form, keeping the element type a parameter:
      Pairwise<T,U>(src, pair: (T,T)->U): ISubscribable<U>
      Zip<T,U,V>(a, b, combine: (T,U)->V): ISubscribable<V>
      Reduce<T,A>(src, seed: A, reducer: (A,T)->A): ISubscribable<A>
  Flattening (MergeMap/SwitchMap/ConcatMap) is NOT nesting in the type: the
  projection returns a stream, but the operator's result is one level.

  The concrete observer + observable classes remain only as the Subscribe
  machinery (they hold the per-subscription state). See the notes doc for the
  runtime sharp edges (count before subscribing, hold the coordinator via Result,
  complete only when all inputs are done, the TSubscriber leak fix).

  This library has NO dependency on the harness or any engine unit - it must stay
  extractable. See docs/features/Async_Core/Async_Core_v1.SPEC.md. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, SyncObjs,
  Wirthy.AsyncBase, Wirthy.AsyncObservable, Wirthy.AsyncSubject;

type
  TPredicate<T> = reference to function(const AValue: T): Boolean;
  TAccumulator<T> = reference to function(const AAcc, AValue: T): T;
  TEquality<T> = reference to function(const A, B: T): Boolean;
  TDeferFactory<T> = reference to function: ISubscribable<T>;
  { A projection to a stream: the flattening operators' key delegate. }
  TStreamMapper<T, U> = reference to function(const AValue: T): ISubscribable<U>;
  { A projection to a plain value: the pairwise operator turns a pair into U. }
  TPairMapper<T, U> = reference to function(const APrev, ACurr: T): U;
  { A combine of two element types into a third: Zip, CombineLatest, WithLatestFrom. }
  TCombiner<T, U, V> = reference to function(const A: T; const B: U): V;
  { A fold with a SEPARATE accumulator type: Reduce. }
  TReducer<T, A> = reference to function(const AAcc: A; const AValue: T): A;
  { An error projection: CatchError maps an error to a fallback stream. }
  TErrorMapper<T> = reference to function(const AError: Exception): ISubscribable<T>;
  { A predicate over the whole stream: Every, ThrowIfEmpty. }
  TVoidPredicate = reference to function: Boolean;

  { --- Observers (one per rule) ------------------------------------------ }

  TScanObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FAcc: T;
    FAccumulator: TAccumulator<T>;
  public
    constructor Create(const ADown: IObserver<T>; const ASeed: T;
      const AAccumulator: TAccumulator<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TFilterObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FPredicate: TPredicate<T>;
  public
    constructor Create(const ADown: IObserver<T>; const APredicate: TPredicate<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TTakeObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FCount: Integer;
    FSeen: Integer;
    FDone: Boolean;
  public
    constructor Create(const ADown: IObserver<T>; const ACount: Integer);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TSkipObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FCount: Integer;
    FSeen: Integer;
  public
    constructor Create(const ADown: IObserver<T>; const ACount: Integer);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TTakeWhileObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FPredicate: TPredicate<T>;
    FDone: Boolean;
  public
    constructor Create(const ADown: IObserver<T>; const APredicate: TPredicate<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TSkipWhileObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FPredicate: TPredicate<T>;
    FSkipping: Boolean;
  public
    constructor Create(const ADown: IObserver<T>; const APredicate: TPredicate<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TDistinctObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FEquals: TEquality<T>;
    FPrev: T;
    FHasPrev: Boolean;
  public
    constructor Create(const ADown: IObserver<T>; const AEquals: TEquality<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TMapObserver<T, U> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<U>;
    FMapper: TMapper<T, U>;
  public
    constructor Create(const ADown: IObserver<U>; const AMapper: TMapper<T, U>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  { --- Observables (the Subscribe seam; no closures) --------------------- }

  TJustObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FValue: T;
  public
    constructor Create(const AValue: T);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TFromArrayObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FValues: TArray<T>;
  public
    constructor Create(const AValues: TArray<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TRangeObservable = class(TInterfacedObject, ISubscribable<Integer>)
  private
    FStart, FCount: Integer;
  public
    constructor Create(const AStart, ACount: Integer);
    function Subscribe(const AObserver: IObserver<Integer>): ISubscription;
  end;

  TEmptyObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  public
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TThrowObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FError: Exception;
  public
    constructor Create(const AError: Exception);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TDeferObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FFactory: TDeferFactory<T>;
  public
    constructor Create(const AFactory: TDeferFactory<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TScanObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FSeed: T;
    FAccumulator: TAccumulator<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const ASeed: T;
      const AAccumulator: TAccumulator<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TFilterObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FPredicate: TPredicate<T>;
  public
    constructor Create(const ASource: ISubscribable<T>;
      const APredicate: TPredicate<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TTakeObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FCount: Integer;
  public
    constructor Create(const ASource: ISubscribable<T>; const ACount: Integer);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TSkipObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FCount: Integer;
  public
    constructor Create(const ASource: ISubscribable<T>; const ACount: Integer);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TTakeWhileObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FPredicate: TPredicate<T>;
  public
    constructor Create(const ASource: ISubscribable<T>;
      const APredicate: TPredicate<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TSkipWhileObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FPredicate: TPredicate<T>;
  public
    constructor Create(const ASource: ISubscribable<T>;
      const APredicate: TPredicate<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TDistinctObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FEquals: TEquality<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const AEquals: TEquality<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TMapObservable<T, U> = class(TInterfacedObject, ISubscribable<U>)
  private
    FSource: ISubscribable<T>;
    FMapper: TMapper<T, U>;
  public
    constructor Create(const ASource: ISubscribable<T>;
      const AMapper: TMapper<T, U>);
    function Subscribe(const AObserver: IObserver<U>): ISubscription;
  end;

  { --- Coordinating operators (fan-in and flattening) ------------------- }

  { Counts outstanding sources/inner streams; completes the downstream only
    when all are done. Shared by Merge and MergeMap. }
  TMergeObserver<T> = class(TInterfacedObject, IObserver<T>, ISubscription)
  private
    FDown: IObserver<T>;
    FLock: TCriticalSection;
    FRemaining: Integer;
    FSourceDone: Boolean;
  public
    constructor Create(const ADown: IObserver<T>);
    destructor Destroy; override;
    procedure AddInner;
    procedure SourceCompleted;
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TMergeObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSources: TArray<ISubscribable<T>>;
  public
    constructor Create(const ASources: TArray<ISubscribable<T>>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Sequential fan-in: subscribe each source only after the previous completes. }
  TConcatObserver<T> = class(TInterfacedObject, IObserver<T>, ISubscription)
  private
    FDown: IObserver<T>;
    FSources: TArray<ISubscribable<T>>;
    FIndex: Integer;
    FDone: Boolean;
    procedure SubscribeNext;
  public
    constructor Create(const ADown: IObserver<T>; const ASources: TArray<ISubscribable<T>>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TConcatObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSources: TArray<ISubscribable<T>>;
  public
    constructor Create(const ASources: TArray<ISubscribable<T>>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TFlattenMode = (fmMerge, fmSwitch, fmConcat, fmExhaust);

  { Projects each source value to an inner stream and flattens: MergeMap keeps
    all inners live, SwitchMap keeps only the newest, ConcatMap runs them in
    order. The RESULT is one level (ISubscribable<U>); the nesting is runtime. }
  TFlattenObserver<T, U> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<U>;
    FProject: TStreamMapper<T, U>;
    FMode: TFlattenMode;
    FLock: TCriticalSection;
    FSourceDone: Boolean;
    FActive: Integer;
    FCurrent: ISubscription;   { switch: the live inner }
    FQueue: TArray<ISubscribable<U>>;  { concat: pending inners }
    FRunning: Boolean;
    procedure InnerNext(const AValue: U);
    procedure InnerDone;
    procedure SubscribeInner(const AInner: ISubscribable<U>);
    procedure DrainConcat;
  public
    constructor Create(const ADown: IObserver<U>; const AProject: TStreamMapper<T, U>;
      const AMode: TFlattenMode);
    destructor Destroy; override;
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TFlattenObservable<T, U> = class(TInterfacedObject, ISubscribable<U>)
  private
    FSource: ISubscribable<T>;
    FProject: TStreamMapper<T, U>;
    FMode: TFlattenMode;
  public
    constructor Create(const ASource: ISubscribable<T>;
      const AProject: TStreamMapper<T, U>; const AMode: TFlattenMode);
    function Subscribe(const AObserver: IObserver<U>): ISubscription;
  end;

  { Expand: emit each source value, then feed every emitted value back through
    the projection and merge the results (a bounded breadth-first unfold). The
    projection must be finite - an unbounded one never terminates, exactly as in
    RxJS. The element type stays T, so this is one level: not blocked. }
  TExpandObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FProject: TStreamMapper<T, T>;
    FLock: TCriticalSection;
    FSourceDone: Boolean;
    FActive: Integer;
    procedure InnerNext(const AValue: T);
    procedure InnerDone;
    procedure SubscribeInner(const AInner: ISubscribable<T>);
  public
    constructor Create(const ADown: IObserver<T>; const AProject: TStreamMapper<T, T>);
    destructor Destroy; override;
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TExpandObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FProject: TStreamMapper<T, T>;
  public
    constructor Create(const ASource: ISubscribable<T>;
      const AProject: TStreamMapper<T, T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Two-stream combine by a combiner function (no tuple type). A coordinator
    buffers each side and emits a combined value per matched pair; two thin
    observers push each side in (one class cannot implement IObserver<T> and
    IObserver<U> at once - the method names collide). }
  TZipCoordinator<T, U, V> = class(TInterfacedObject, ISubscription)
  private
    FDown: IObserver<V>;
    FCombine: TCombiner<T, U, V>;
    FLeft: TArray<T>;
    FRight: TArray<U>;
    FLeftDone: Boolean;
    FRightDone: Boolean;
    FClosed: Boolean;
    procedure TryEmit;
  public
    constructor Create(const ADown: IObserver<V>; const ACombine: TCombiner<T, U, V>);
    procedure PushLeft(const AValue: T);
    procedure PushRight(const AValue: U);
    procedure LeftDone;
    procedure RightDone;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TZipLeftObserver<T, U, V> = class(TInterfacedObject, IObserver<T>)
  private
    FCoord: TZipCoordinator<T, U, V>;
  public
    constructor Create(const ACoord: TZipCoordinator<T, U, V>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TZipRightObserver<T, U, V> = class(TInterfacedObject, IObserver<U>)
  private
    FCoord: TZipCoordinator<T, U, V>;
  public
    constructor Create(const ACoord: TZipCoordinator<T, U, V>);
    procedure OnNext(const AValue: U);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TZipObservable<T, U, V> = class(TInterfacedObject, ISubscribable<V>)
  private
    FLeft: ISubscribable<T>;
    FRight: ISubscribable<U>;
    FCombine: TCombiner<T, U, V>;
  public
    constructor Create(const ALeft: ISubscribable<T>;
      const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>);
    function Subscribe(const AObserver: IObserver<V>): ISubscription;
  end;

  { WithLatestFrom: emit a combined value on each LEFT value, paired with the
    latest RIGHT value; right values seen before the first left value are
    ignored, and the result completes with the left. Same coordinator shape as
    Zip (two single-type observers push each side in). }
  TWithLatestCoordinator<T, U, V> = class(TInterfacedObject, ISubscription)
  private
    FDown: IObserver<V>;
    FCombine: TCombiner<T, U, V>;
    FLatest: U;
    FHasLatest: Boolean;
    FClosed: Boolean;
  public
    constructor Create(const ADown: IObserver<V>; const ACombine: TCombiner<T, U, V>);
    procedure PushLeft(const AValue: T);
    procedure PushRight(const AValue: U);
    procedure RightDone;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TWithLatestLeftObserver<T, U, V> = class(TInterfacedObject, IObserver<T>)
  private
    FCoord: TWithLatestCoordinator<T, U, V>;
  public
    constructor Create(const ACoord: TWithLatestCoordinator<T, U, V>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TWithLatestRightObserver<T, U, V> = class(TInterfacedObject, IObserver<U>)
  private
    FCoord: TWithLatestCoordinator<T, U, V>;
  public
    constructor Create(const ACoord: TWithLatestCoordinator<T, U, V>);
    procedure OnNext(const AValue: U);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TWithLatestObservable<T, U, V> = class(TInterfacedObject, ISubscribable<V>)
  private
    FLeft: ISubscribable<T>;
    FRight: ISubscribable<U>;
    FCombine: TCombiner<T, U, V>;
  public
    constructor Create(const ALeft: ISubscribable<T>;
      const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>);
    function Subscribe(const AObserver: IObserver<V>): ISubscription;
  end;

  TReduceObserver<T, A> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<A>;
    FAcc: A;
    FReducer: TReducer<T, A>;
  public
    constructor Create(const ADown: IObserver<A>; const ASeed: A;
      const AReducer: TReducer<T, A>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TReduceObservable<T, A> = class(TInterfacedObject, ISubscribable<A>)
  private
    FSource: ISubscribable<T>;
    FSeed: A;
    FReducer: TReducer<T, A>;
  public
    constructor Create(const ASource: ISubscribable<T>; const ASeed: A;
      const AReducer: TReducer<T, A>);
    function Subscribe(const AObserver: IObserver<A>): ISubscription;
  end;

  TPairwiseObserver<T, U> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<U>;
    FPair: TPairMapper<T, U>;
    FPrev: T;
    FHasPrev: Boolean;
  public
    constructor Create(const ADown: IObserver<U>; const APair: TPairMapper<T, U>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TPairwiseObservable<T, U> = class(TInterfacedObject, ISubscribable<U>)
  private
    FSource: ISubscribable<T>;
    FPair: TPairMapper<T, U>;
  public
    constructor Create(const ASource: ISubscribable<T>; const APair: TPairMapper<T, U>);
    function Subscribe(const AObserver: IObserver<U>): ISubscription;
  end;

  { An operator as a first-class value (RxJS OperatorFunction): same-type in and
    out. Built by a curried factory, e.g. FilterOp<Integer>(pred). }
  IOperator<T> = interface
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;

  { A type-changing operator as a value (for Map): T in, U out. }
  IMapOperator<T, U> = interface
    function Apply(const A: ISubscribable<T>): ISubscribable<U>;
  end;

  { The concrete operator classes behind the curried factories. }
  TFilterOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FPredicate: TPredicate<T>;
  public
    constructor Create(const APredicate: TPredicate<T>);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TTakeOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FCount: Integer;
  public
    constructor Create(const ACount: Integer);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TSkipOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FCount: Integer;
  public
    constructor Create(const ACount: Integer);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TTakeWhileOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FPredicate: TPredicate<T>;
  public
    constructor Create(const APredicate: TPredicate<T>);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TSkipWhileOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FPredicate: TPredicate<T>;
  public
    constructor Create(const APredicate: TPredicate<T>);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TDistinctOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FEquals: TEquality<T>;
  public
    constructor Create(const AEquals: TEquality<T>);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TFirstOperator<T> = class(TInterfacedObject, IOperator<T>)
  public
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TElementAtOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FIndex: Integer;
  public
    constructor Create(const AIndex: Integer);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;

  TTapObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FAction: TAction<T>;
  public
    constructor Create(const ADown: IObserver<T>; const AAction: TAction<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TTapObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FAction: TAction<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const AAction: TAction<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TIgnoreObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
  public
    constructor Create(const ASource: ISubscribable<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TIgnoreObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
  public
    constructor Create(const ADown: IObserver<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TStartWithObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FValue: T;
  public
    constructor Create(const ASource: ISubscribable<T>; const AValue: T);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TEndWithObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FValue: T;
  public
    constructor Create(const ADown: IObserver<T>; const AValue: T);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TEndWithObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FValue: T;
  public
    constructor Create(const ASource: ISubscribable<T>; const AValue: T);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TDistinctAllObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FEquals: TEquality<T>;
    FSeen: TArray<T>;
  public
    constructor Create(const ADown: IObserver<T>; const AEquals: TEquality<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TDistinctAllObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FEquals: TEquality<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const AEquals: TEquality<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TLastObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FLast: T;
    FHas: Boolean;
  public
    constructor Create(const ADown: IObserver<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TLastObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
  public
    constructor Create(const ASource: ISubscribable<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Single: exactly one value, emitted on completion; errors if the source is
    empty or emits more than one (the second value errors immediately). }
  TSingleObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FValue: T;
    FHas: Boolean;
    FClosed: Boolean;
  public
    constructor Create(const ADown: IObserver<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TSingleObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
  public
    constructor Create(const ASource: ISubscribable<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TCountObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<Integer>;
    FN: Integer;
  public
    constructor Create(const ADown: IObserver<Integer>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TCountObservable<T> = class(TInterfacedObject, ISubscribable<Integer>)
  private
    FSource: ISubscribable<T>;
  public
    constructor Create(const ASource: ISubscribable<T>);
    function Subscribe(const AObserver: IObserver<Integer>): ISubscription;
  end;

  TCatchObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FHandler: TErrorMapper<T>;
    FHandled: Boolean;
  public
    constructor Create(const ADown: IObserver<T>; const AHandler: TErrorMapper<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TCatchObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FHandler: TErrorMapper<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const AHandler: TErrorMapper<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TFinalizeObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FAction: TAction0;
    FRan: Boolean;
    procedure RunOnce;
  public
    constructor Create(const ADown: IObserver<T>; const AAction: TAction0);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TFinalizeObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FAction: TAction0;
  public
    constructor Create(const ASource: ISubscribable<T>; const AAction: TAction0);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TRetryObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FCount: Integer;
  public
    constructor Create(const ASource: ISubscribable<T>; const ACount: Integer);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Resubscribes the source on error until the count is spent. A concrete
    observer (not a closure): the closure form captured the observer itself,
    an observer -> closure -> observer reference cycle that leaked. Mirrors
    TRepeatObserver. }
  TRetryObserver<T> = class(TInterfacedObject, IObserver<T>, ISubscription)
  private
    FSource: ISubscribable<T>;
    FDown: IObserver<T>;
    FLeft: Integer;
    FClosed: Boolean;
  public
    constructor Create(const ASource: ISubscribable<T>; const ADown: IObserver<T>;
      const ACount: Integer);
    procedure Start;
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TCombineLatestCoordinator<T, U, V> = class(TInterfacedObject, ISubscription)
  private
    FDown: IObserver<V>;
    FCombine: TCombiner<T, U, V>;
    FLastT: T;
    FLastU: U;
    FHasT: Boolean;
    FHasU: Boolean;
    FClosed: Boolean;
    FTDone: Boolean;
    FUDone: Boolean;
    procedure TryEmit;
  public
    constructor Create(const ADown: IObserver<V>; const ACombine: TCombiner<T, U, V>);
    procedure PushT(const AValue: T);
    procedure PushU(const AValue: U);
    procedure TDone;
    procedure UDone;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TCLTObserverT<T, U, V> = class(TInterfacedObject, IObserver<T>)
  private
    FC: TCombineLatestCoordinator<T, U, V>;
  public
    constructor Create(const AC: TCombineLatestCoordinator<T, U, V>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TCLTObserverU<T, U, V> = class(TInterfacedObject, IObserver<U>)
  private
    FC: TCombineLatestCoordinator<T, U, V>;
  public
    constructor Create(const AC: TCombineLatestCoordinator<T, U, V>);
    procedure OnNext(const AValue: U);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TCombineLatestObservable<T, U, V> = class(TInterfacedObject, ISubscribable<V>)
  private
    FLeft: ISubscribable<T>;
    FRight: ISubscribable<U>;
    FCombine: TCombiner<T, U, V>;
  public
    constructor Create(const ALeft: ISubscribable<T>;
      const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>);
    function Subscribe(const AObserver: IObserver<V>): ISubscription;
  end;

  { Curried factories' concrete classes. }
  TMapOperator<T, U> = class(TInterfacedObject, IMapOperator<T, U>)
  private
    FMapper: TMapper<T, U>;
  public
    constructor Create(const AMapper: TMapper<T, U>);
    function Apply(const A: ISubscribable<T>): ISubscribable<U>;
  end;
  TScanOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FSeed: T;
    FAccumulator: TAccumulator<T>;
  public
    constructor Create(const ASeed: T; const AAccumulator: TAccumulator<T>);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TTapOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FAction: TAction<T>;
  public
    constructor Create(const AAction: TAction<T>);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TDistinctAllOperator<T> = class(TInterfacedObject, IOperator<T>)
  private
    FEquals: TEquality<T>;
  public
    constructor Create(const AEquals: TEquality<T>);
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TIgnoreOperator<T> = class(TInterfacedObject, IOperator<T>)
  public
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;
  TLastOperator<T> = class(TInterfacedObject, IOperator<T>)
  public
    function Apply(const A: ISubscribable<T>): ISubscribable<T>;
  end;


  { --- Sources (free functions) ----------------------------------------- }
  function Just<T>(const AValue: T): ISubscribable<T>;
  function FromArray<T>(const AValues: TArray<T>): ISubscribable<T>;
  function Range(AStart, ACount: Integer): ISubscribable<Integer>;
  function Empty<T>: ISubscribable<T>;
  function ThrowError<T>(const AError: Exception): ISubscribable<T>;
  function Defer<T>(const AFactory: TDeferFactory<T>): ISubscribable<T>;

  { --- Operators as pure functions of a source (the primitives) -------- }
  function Map<T, U>(const ASource: ISubscribable<T>;
    const AMapper: TMapper<T, U>): ISubscribable<U>;
  function Scan<T>(const ASource: ISubscribable<T>; const ASeed: T;
    const AAccumulator: TAccumulator<T>): ISubscribable<T>;
  function Filter<T>(const ASource: ISubscribable<T>;
    const APredicate: TPredicate<T>): ISubscribable<T>;
  function Take<T>(const ASource: ISubscribable<T>;
    const ACount: Integer): ISubscribable<T>;
  function Skip<T>(const ASource: ISubscribable<T>;
    const ACount: Integer): ISubscribable<T>;
  function TakeWhile<T>(const ASource: ISubscribable<T>;
    const APredicate: TPredicate<T>): ISubscribable<T>;
  function SkipWhile<T>(const ASource: ISubscribable<T>;
    const APredicate: TPredicate<T>): ISubscribable<T>;
  function DistinctUntilChanged<T>(const ASource: ISubscribable<T>;
    const AEquals: TEquality<T>): ISubscribable<T>;
  function First<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
  function ElementAt<T>(const ASource: ISubscribable<T>;
    const AIndex: Integer): ISubscribable<T>;
  function Merge<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;
  function Concat<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;
  function MergeMap<T, U>(const ASource: ISubscribable<T>;
    const AProject: TStreamMapper<T, U>): ISubscribable<U>;
  function SwitchMap<T, U>(const ASource: ISubscribable<T>;
    const AProject: TStreamMapper<T, U>): ISubscribable<U>;
  function ConcatMap<T, U>(const ASource: ISubscribable<T>;
    const AProject: TStreamMapper<T, U>): ISubscribable<U>;
  function ExhaustMap<T, U>(const ASource: ISubscribable<T>;
    const AProject: TStreamMapper<T, U>): ISubscribable<U>;
  function Expand<T>(const ASource: ISubscribable<T>;
    const AProject: TStreamMapper<T, T>): ISubscribable<T>;
  function Zip<T, U, V>(const ALeft: ISubscribable<T>;
    const ARight: ISubscribable<U>;
    const ACombine: TCombiner<T, U, V>): ISubscribable<V>;
  function Reduce<T, A>(const ASource: ISubscribable<T>; const ASeed: A;
    const AReducer: TReducer<T, A>): ISubscribable<A>;
  function Pairwise<T, U>(const ASource: ISubscribable<T>;
    const APair: TPairMapper<T, U>): ISubscribable<U>;

  { --- Curried operator factories (RxJS: filter(pred) -> operator) ----- }
  function FilterOp<T>(const APredicate: TPredicate<T>): IOperator<T>;
  function TakeOp<T>(const ACount: Integer): IOperator<T>;
  function SkipOp<T>(const ACount: Integer): IOperator<T>;
  function TakeWhileOp<T>(const APredicate: TPredicate<T>): IOperator<T>;
  function SkipWhileOp<T>(const APredicate: TPredicate<T>): IOperator<T>;
  function DistinctUntilChangedOp<T>(const AEquals: TEquality<T>): IOperator<T>;
  function FirstOp<T>: IOperator<T>;
  function ElementAtOp<T>(const AIndex: Integer): IOperator<T>;

  { --- Pipe: reduce a source over an array of operators ----------------- }
  function Pipe<T>(const A: ISubscribable<T>;
    const AOps: TArray<IOperator<T> >): ISubscribable<T>;

  { --- More operators (free functions) ---------------------------------- }
  function Tap<T>(const ASource: ISubscribable<T>;
    const AAction: TAction<T>): ISubscribable<T>;
  function IgnoreElements<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
  function StartWith<T>(const ASource: ISubscribable<T>;
    const AValue: T): ISubscribable<T>;
  function EndWith<T>(const ASource: ISubscribable<T>;
    const AValue: T): ISubscribable<T>;
  function Distinct<T>(const ASource: ISubscribable<T>;
    const AEquals: TEquality<T>): ISubscribable<T>;
  function Last<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
  function Single<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
  function Count<T>(const ASource: ISubscribable<T>): ISubscribable<Integer>;
  function CatchError<T>(const ASource: ISubscribable<T>;
    const AHandler: TErrorMapper<T>): ISubscribable<T>;
  function Finalize<T>(const ASource: ISubscribable<T>;
    const AAction: TAction0): ISubscribable<T>;
  function Retry<T>(const ASource: ISubscribable<T>;
    const ACount: Integer): ISubscribable<T>;
  function CombineLatest<T, U, V>(const ALeft: ISubscribable<T>;
    const ARight: ISubscribable<U>;
    const ACombine: TCombiner<T, U, V>): ISubscribable<V>;
  function WithLatestFrom<T, U, V>(const ALeft: ISubscribable<T>;
    const ARight: ISubscribable<U>;
    const ACombine: TCombiner<T, U, V>): ISubscribable<V>;
  function Race<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;

  { --- More curried operator factories ---------------------------------- }
  function MapOp<T, U>(const AMapper: TMapper<T, U>): IMapOperator<T, U>;
  function ScanOp<T>(const ASeed: T;
    const AAccumulator: TAccumulator<T>): IOperator<T>;
  function TapOp<T>(const AAction: TAction<T>): IOperator<T>;
  function DistinctOp<T>(const AEquals: TEquality<T>): IOperator<T>;
  function IgnoreElementsOp<T>: IOperator<T>;
  function LastOp<T>: IOperator<T>;

  { --- Multicasting (Phase 8) ------------------------------------------- }

type
  { A connectable observable: a hot subject fed by a source, but only once
    Connect is called. Subscribers before Connect wait; Connect starts the
    source and returns the connection. }
  IConnectableObservable<T> = interface(ISubscribable<T>)
    function Connect: ISubscription;
  end;

  TConnectableObservable<T> = class(TInterfacedObject, IConnectableObservable<T>)
  private
    FSource: ISubscribable<T>;
    FSubject: ISubject<T>;
    FLock: TCriticalSection;
    FConnection: ISubscription;
    FConnected: Boolean;
  public
    constructor Create(const ASource: ISubscribable<T>; const ASubject: ISubject<T>);
    destructor Destroy; override;
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
    function Connect: ISubscription;
  end;

  { An auto-connecting shared observable: the first subscriber connects, the
    source runs once for all subscribers, and the connection drops when the last
    unsubscribes (ref-count). }
  TSharedObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FConnectable: IConnectableObservable<T>;
    FLock: TCriticalSection;
    FCount: Integer;
    FConnection: ISubscription;
  public
    constructor Create(const ASource: ISubscribable<T>;
      const AConnectable: IConnectableObservable<T>);
    destructor Destroy; override;
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { The observable for the multicasting free functions. }
  function Multicast<T>(const ASource: ISubscribable<T>;
    const ASubject: ISubject<T>): IConnectableObservable<T>;
  function Publish<T>(const ASource: ISubscribable<T>): IConnectableObservable<T>;
  function PublishReplay<T>(const ASource: ISubscribable<T>;
    const ABufferSize: Integer): IConnectableObservable<T>;
  function PublishLast<T>(const ASource: ISubscribable<T>): IConnectableObservable<T>;
  function PublishBehavior<T>(const ASource: ISubscribable<T>;
    const AInitial: T): IConnectableObservable<T>;
  function Share<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
  function ShareReplay<T>(const ASource: ISubscribable<T>;
    const ABufferSize: Integer): ISubscribable<T>;
  { RefCount: turn a connectable into a shared observable that connects on the
    first subscriber and disconnects on the last (the Share semantics, explicit). }
  function RefCount<T>(const AConnectable: IConnectableObservable<T>): ISubscribable<T>;

type
  { --- Remaining error and utility operators ---------------------------- }

  { Repeat: resubscribe on completion, N times (0 = forever). }
  TRepeatObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FCount: Integer;
  public
    constructor Create(const ASource: ISubscribable<T>; const ACount: Integer);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Resubscribes the source on completion until the count is spent (0 = forever).
    A concrete observer (not a closure) so it does not capture itself. }
  TRepeatObserver<T> = class(TInterfacedObject, IObserver<T>, ISubscription)
  private
    FSource: ISubscribable<T>;
    FDown: IObserver<T>;
    FLeft: Integer;
    FClosed: Boolean;
  public
    constructor Create(const ASource: ISubscribable<T>; const ADown: IObserver<T>;
      const ACount: Integer);
    procedure Start;
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  { ThrowIfEmpty: error on completion if no value was seen. }
  TThrowIfEmptyObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FHas: Boolean;
  public
    constructor Create(const ADown: IObserver<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TThrowIfEmptyObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
  public
    constructor Create(const ASource: ISubscribable<T>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { DefaultIfEmpty: emit a default value if the source is empty. }
  TDefaultIfEmptyObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FDefault: T;
    FHas: Boolean;
  public
    constructor Create(const ADown: IObserver<T>; const ADefault: T);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TDefaultIfEmptyObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FDefault: T;
  public
    constructor Create(const ASource: ISubscribable<T>; const ADefault: T);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Every: emit one Boolean on completion (all values match?). }
  TEveryObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<Boolean>;
    FPredicate: TPredicate<T>;
    FAll: Boolean;
  public
    constructor Create(const ADown: IObserver<Boolean>; const APredicate: TPredicate<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TEveryObservable<T> = class(TInterfacedObject, ISubscribable<Boolean>)
  private
    FSource: ISubscribable<T>;
    FPredicate: TPredicate<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const APredicate: TPredicate<T>);
    function Subscribe(const AObserver: IObserver<Boolean>): ISubscription;
  end;

  { IsEmpty: emit one Boolean on completion (no values?). }
  TIsEmptyObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<Boolean>;
    FSaw: Boolean;
  public
    constructor Create(const ADown: IObserver<Boolean>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TIsEmptyObservable<T> = class(TInterfacedObject, ISubscribable<Boolean>)
  private
    FSource: ISubscribable<T>;
  public
    constructor Create(const ASource: ISubscribable<T>);
    function Subscribe(const AObserver: IObserver<Boolean>): ISubscription;
  end;

  { Materialize / Dematerialize: a stream <-> a stream of notifications. }
  TNotificationKind = (nkNext, nkError, nkComplete);
  TNotification<T> = record
    Kind: TNotificationKind;
    Value: T;
    Error: Exception;
  end;

  TMaterializeObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<TNotification<T>>;
  public
    constructor Create(const ADown: IObserver<TNotification<T>>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TMaterializeObservable<T> = class(TInterfacedObject, ISubscribable<TNotification<T>>)
  private
    FSource: ISubscribable<T>;
  public
    constructor Create(const ASource: ISubscribable<T>);
    function Subscribe(const AObserver: IObserver<TNotification<T>>): ISubscription;
  end;

  TDematerializeObserver<T> = class(TInterfacedObject, IObserver<TNotification<T>>)
  private
    FDown: IObserver<T>;
    FClosed: Boolean;
  public
    constructor Create(const ADown: IObserver<T>);
    procedure OnNext(const AValue: TNotification<T>);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TDematerializeObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<TNotification<T>>;
  public
    constructor Create(const ASource: ISubscribable<TNotification<T>>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { RetryWhen: on error, call the handler to decide whether to resubscribe. }
  TRetryDecider = reference to function(const AAttempt: Integer;
    const AError: Exception): Boolean;

  { RepeatWhen: on completion, call the handler to decide whether to resubscribe
    (the completion-side mirror of TRetryDecider). }
  TRepeatDecider = reference to function(const AAttempt: Integer): Boolean;

  { A three-way comparison for Max/Min: <0, 0, >0. }
  TComparer<T> = reference to function(const A, B: T): Integer;

  TRetryWhenObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FDecider: TRetryDecider;
  public
    constructor Create(const ASource: ISubscribable<T>; const ADecider: TRetryDecider);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Resubscribes the source on error while the decider says yes. A concrete
    observer so it does not capture itself. }
  TRetryWhenObserver<T> = class(TInterfacedObject, IObserver<T>, ISubscription)
  private
    FSource: ISubscribable<T>;
    FDown: IObserver<T>;
    FDecider: TRetryDecider;
    FAttempt: Integer;
    FClosed: Boolean;
  public
    constructor Create(const ASource: ISubscribable<T>; const ADown: IObserver<T>;
      const ADecider: TRetryDecider);
    procedure Start;
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  { --- Observers for the extra operators -------------------------------- }

  { RepeatWhen: resubscribes the source on completion while the decider says yes. }
  TRepeatWhenObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FDecider: TRepeatDecider;
  public
    constructor Create(const ASource: ISubscribable<T>; const ADecider: TRepeatDecider);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  TRepeatWhenObserver<T> = class(TInterfacedObject, IObserver<T>, ISubscription)
  private
    FSource: ISubscribable<T>;
    FDown: IObserver<T>;
    FDecider: TRepeatDecider;
    FAttempt: Integer;
    FClosed: Boolean;
  public
    constructor Create(const ASource: ISubscribable<T>; const ADown: IObserver<T>;
      const ADecider: TRepeatDecider);
    procedure Start;
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  { OnErrorResumeNext: concatenate the sources, continuing on the next one after
    an error (the error is dropped). Mirrors TConcatObserver, but an OnError
    advances to the next source instead of terminating. }
  TResumeObserver<T> = class(TInterfacedObject, IObserver<T>, ISubscription)
  private
    FDown: IObserver<T>;
    FSources: TArray<ISubscribable<T>>;
    FIndex: Integer;
    FDone: Boolean;
    procedure SubscribeNext;
  public
    constructor Create(const ADown: IObserver<T>; const ASources: TArray<ISubscribable<T>>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TResumeObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSources: TArray<ISubscribable<T>>;
  public
    constructor Create(const ASources: TArray<ISubscribable<T>>);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Max / Min: the extremum, emitted on completion; empty emits nothing (RxJS). }
  TExtremeMode = (emMax, emMin);
  TExtremeObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<T>;
    FComparer: TComparer<T>;
    FMode: TExtremeMode;
    FBest: T;
    FHas: Boolean;
  public
    constructor Create(const ADown: IObserver<T>; const AComparer: TComparer<T>;
      const AMode: TExtremeMode);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TExtremeObservable<T> = class(TInterfacedObject, ISubscribable<T>)
  private
    FSource: ISubscribable<T>;
    FComparer: TComparer<T>;
    FMode: TExtremeMode;
  public
    constructor Create(const ASource: ISubscribable<T>; const AComparer: TComparer<T>;
      const AMode: TExtremeMode);
    function Subscribe(const AObserver: IObserver<T>): ISubscription;
  end;

  { Find / FindIndex: the first match (a projection that yields a Boolean, so a
    match can carry a computed value), emitted on match; empty if none. }
  TFindObserver<T, R> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<R>;
    FMapper: TMapper<T, R>;
    FMatch: TPredicate<T>;
    FFound: Boolean;
  public
    constructor Create(const ADown: IObserver<R>; const AMapper: TMapper<T, R>;
      const AMatch: TPredicate<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TFindObservable<T, R> = class(TInterfacedObject, ISubscribable<R>)
  private
    FSource: ISubscribable<T>;
    FMapper: TMapper<T, R>;
    FMatch: TPredicate<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const AMapper: TMapper<T, R>;
      const AMatch: TPredicate<T>);
    function Subscribe(const AObserver: IObserver<R>): ISubscription;
  end;

  { FindIndex: the index of the first match (needs a running counter, which the
    value-only Find mapper cannot express). }
  TFindIndexObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FDown: IObserver<Integer>;
    FMatch: TPredicate<T>;
    FIndex: Integer;
    FFound: Boolean;
  public
    constructor Create(const ADown: IObserver<Integer>; const AMatch: TPredicate<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TFindIndexObservable<T> = class(TInterfacedObject, ISubscribable<Integer>)
  private
    FSource: ISubscribable<T>;
    FMatch: TPredicate<T>;
  public
    constructor Create(const ASource: ISubscribable<T>; const AMatch: TPredicate<T>);
    function Subscribe(const AObserver: IObserver<Integer>): ISubscription;
  end;

  { SequenceEqual: emit one Boolean - whether two sources emit equal values
    element-wise and complete together (using the equality relation). Buffers
    both sides and compares on completion (synchronous sources complete one
    side before the other subscribes, so a pairwise compare cannot work). }
  TSequenceEqualCoordinator<T> = class(TInterfacedObject, ISubscription)
  private
    FDown: IObserver<Boolean>;
    FEquals: TEquality<T>;
    FLeft: TArray<T>;
    FRight: TArray<T>;
    FLeftDone: Boolean;
    FRightDone: Boolean;
    FClosed: Boolean;
    procedure TryEmit;
  public
    constructor Create(const ADown: IObserver<Boolean>; const AEquals: TEquality<T>);
    procedure PushLeft(const AValue: T);
    procedure PushRight(const AValue: T);
    procedure LeftDone;
    procedure RightDone;
    procedure Unsubscribe;
    function Closed: Boolean;
  end;

  TSeqEqualLeftObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FCoord: TSequenceEqualCoordinator<T>;
  public
    constructor Create(const ACoord: TSequenceEqualCoordinator<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TSeqEqualRightObserver<T> = class(TInterfacedObject, IObserver<T>)
  private
    FCoord: TSequenceEqualCoordinator<T>;
  public
    constructor Create(const ACoord: TSequenceEqualCoordinator<T>);
    procedure OnNext(const AValue: T);
    procedure OnError(const AError: Exception);
    procedure OnComplete;
  end;

  TSequenceEqualObservable<T> = class(TInterfacedObject, ISubscribable<Boolean>)
  private
    FLeft: ISubscribable<T>;
    FRight: ISubscribable<T>;
    FEquals: TEquality<T>;
  public
    constructor Create(const ALeft: ISubscribable<T>; const ARight: ISubscribable<T>;
      const AEquals: TEquality<T>);
    function Subscribe(const AObserver: IObserver<Boolean>): ISubscription;
  end;

{ --- The Phase 8 surface (free functions) ------------------------------ }
function RepeatCount<T>(const ASource: ISubscribable<T>;
  const ACount: Integer): ISubscribable<T>;
function RetryWhen<T>(const ASource: ISubscribable<T>;
  const ADecider: TRetryDecider): ISubscribable<T>;
function ThrowIfEmpty<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
function DefaultIfEmpty<T>(const ASource: ISubscribable<T>;
  const ADefault: T): ISubscribable<T>;
function Every<T>(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>): ISubscribable<Boolean>;
function IsEmpty<T>(const ASource: ISubscribable<T>): ISubscribable<Boolean>;
function Materialize<T>(const ASource: ISubscribable<T>): ISubscribable<TNotification<T>>;
function Dematerialize<T>(const ASource: ISubscribable<TNotification<T>>): ISubscribable<T>;
function RepeatWhen<T>(const ASource: ISubscribable<T>;
  const ADecider: TRepeatDecider): ISubscribable<T>;
function OnErrorResumeNext<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;
function Max<T>(const ASource: ISubscribable<T>; const AComparer: TComparer<T>): ISubscribable<T>;
function Min<T>(const ASource: ISubscribable<T>; const AComparer: TComparer<T>): ISubscribable<T>;
function Find<T, R>(const ASource: ISubscribable<T>; const AMapper: TMapper<T, R>;
  const AMatch: TPredicate<T>): ISubscribable<R>;
function FindIndex<T>(const ASource: ISubscribable<T>;
  const AMatch: TPredicate<T>): ISubscribable<Integer>;
function SequenceEqual<T>(const ALeft: ISubscribable<T>; const ARight: ISubscribable<T>;
  const AEquals: TEquality<T>): ISubscribable<Boolean>;

implementation

{ Observers }

constructor TScanObserver<T>.Create(const ADown: IObserver<T>; const ASeed: T;
  const AAccumulator: TAccumulator<T>);
begin
  inherited Create;
  FDown := ADown;
  FAcc := ASeed;
  FAccumulator := AAccumulator;
end;

procedure TScanObserver<T>.OnNext(const AValue: T);
begin
  FAcc := FAccumulator(FAcc, AValue);
  FDown.OnNext(FAcc);
end;

procedure TScanObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TScanObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

constructor TFilterObserver<T>.Create(const ADown: IObserver<T>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FDown := ADown;
  FPredicate := APredicate;
end;

procedure TFilterObserver<T>.OnNext(const AValue: T);
begin
  if FPredicate(AValue) then
    FDown.OnNext(AValue);
end;

procedure TFilterObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TFilterObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

constructor TTakeObserver<T>.Create(const ADown: IObserver<T>;
  const ACount: Integer);
begin
  inherited Create;
  FDown := ADown;
  FCount := ACount;
  FSeen := 0;
  FDone := False;
end;

procedure TTakeObserver<T>.OnNext(const AValue: T);
begin
  if FDone then
    Exit;
  if FSeen < FCount then
  begin
    FDown.OnNext(AValue);
    Inc(FSeen);
    if FSeen = FCount then
    begin
      FDone := True;
      FDown.OnComplete;
    end;
  end;
end;

procedure TTakeObserver<T>.OnError(const AError: Exception);
begin
  if FDone then
  begin
    AError.Free;
    Exit;
  end;
  FDown.OnError(AError);
end;

procedure TTakeObserver<T>.OnComplete;
begin
  if FDone then
    Exit;
  FDone := True;
  FDown.OnComplete;
end;

constructor TSkipObserver<T>.Create(const ADown: IObserver<T>;
  const ACount: Integer);
begin
  inherited Create;
  FDown := ADown;
  FCount := ACount;
  FSeen := 0;
end;

procedure TSkipObserver<T>.OnNext(const AValue: T);
begin
  if FSeen >= FCount then
    FDown.OnNext(AValue);
  Inc(FSeen);
end;

procedure TSkipObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TSkipObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

constructor TTakeWhileObserver<T>.Create(const ADown: IObserver<T>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FDown := ADown;
  FPredicate := APredicate;
  FDone := False;
end;

procedure TTakeWhileObserver<T>.OnNext(const AValue: T);
begin
  if FDone then
    Exit;
  if FPredicate(AValue) then
    FDown.OnNext(AValue)
  else
  begin
    FDone := True;
    FDown.OnComplete;
  end;
end;

procedure TTakeWhileObserver<T>.OnError(const AError: Exception);
begin
  if FDone then
  begin
    AError.Free;
    Exit;
  end;
  FDown.OnError(AError);
end;

procedure TTakeWhileObserver<T>.OnComplete;
begin
  if FDone then
    Exit;
  FDone := True;
  FDown.OnComplete;
end;

constructor TSkipWhileObserver<T>.Create(const ADown: IObserver<T>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FDown := ADown;
  FPredicate := APredicate;
  FSkipping := True;
end;

procedure TSkipWhileObserver<T>.OnNext(const AValue: T);
begin
  if FSkipping and FPredicate(AValue) then
    Exit;
  FSkipping := False;
  FDown.OnNext(AValue);
end;

procedure TSkipWhileObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TSkipWhileObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

constructor TDistinctObserver<T>.Create(const ADown: IObserver<T>;
  const AEquals: TEquality<T>);
begin
  inherited Create;
  FDown := ADown;
  FEquals := AEquals;
  FHasPrev := False;
end;

procedure TDistinctObserver<T>.OnNext(const AValue: T);
begin
  if FHasPrev and FEquals(FPrev, AValue) then
    Exit;
  FPrev := AValue;
  FHasPrev := True;
  FDown.OnNext(AValue);
end;

procedure TDistinctObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TDistinctObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

constructor TMapObserver<T, U>.Create(const ADown: IObserver<U>;
  const AMapper: TMapper<T, U>);
begin
  inherited Create;
  FDown := ADown;
  FMapper := AMapper;
end;

procedure TMapObserver<T, U>.OnNext(const AValue: T);
begin
  FDown.OnNext(FMapper(AValue));
end;

procedure TMapObserver<T, U>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TMapObserver<T, U>.OnComplete;
begin
  FDown.OnComplete;
end;

{ Sources }

constructor TJustObservable<T>.Create(const AValue: T);
begin
  inherited Create;
  FValue := AValue;
end;

function TJustObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Sub: TSubscriber<T>;
begin
  Sub := TSubscriber<T>.Create(AObserver);
  Sub.SetUpstream(TClosureSubscription.Create(nil));
  Sub.OnNext(FValue);
  Sub.OnComplete;
  Result := Sub;
end;

constructor TFromArrayObservable<T>.Create(const AValues: TArray<T>);
begin
  inherited Create;
  FValues := AValues;
end;

function TFromArrayObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Sub: TSubscriber<T>;
  I: Integer;
begin
  Sub := TSubscriber<T>.Create(AObserver);
  Sub.SetUpstream(TClosureSubscription.Create(nil));
  for I := 0 to High(FValues) do
    Sub.OnNext(FValues[I]);
  Sub.OnComplete;
  Result := Sub;
end;

constructor TRangeObservable.Create(const AStart, ACount: Integer);
begin
  inherited Create;
  FStart := AStart;
  FCount := ACount;
end;

function TRangeObservable.Subscribe(const AObserver: IObserver<Integer>): ISubscription;
var
  Sub: TSubscriber<Integer>;
  I: Integer;
begin
  Sub := TSubscriber<Integer>.Create(AObserver);
  Sub.SetUpstream(TClosureSubscription.Create(nil));
  for I := 0 to FCount - 1 do
    Sub.OnNext(FStart + I);
  Sub.OnComplete;
  Result := Sub;
end;

function TEmptyObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Sub: TSubscriber<T>;
begin
  Sub := TSubscriber<T>.Create(AObserver);
  Sub.SetUpstream(TClosureSubscription.Create(nil));
  Sub.OnComplete;
  Result := Sub;
end;

constructor TThrowObservable<T>.Create(const AError: Exception);
begin
  inherited Create;
  FError := AError;
end;

function TThrowObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Sub: TSubscriber<T>;
begin
  Sub := TSubscriber<T>.Create(AObserver);
  Sub.SetUpstream(TClosureSubscription.Create(nil));
  Sub.OnError(FError);
  Result := Sub;
end;

constructor TDeferObservable<T>.Create(const AFactory: TDeferFactory<T>);
begin
  inherited Create;
  FFactory := AFactory;
end;

function TDeferObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FFactory().Subscribe(AObserver);
end;

{ Same-type operators }

constructor TScanObservable<T>.Create(const ASource: ISubscribable<T>;
  const ASeed: T; const AAccumulator: TAccumulator<T>);
begin
  inherited Create;
  FSource := ASource;
  FSeed := ASeed;
  FAccumulator := AAccumulator;
end;

function TScanObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TScanObserver<T>.Create(AObserver, FSeed,
    FAccumulator));
end;

constructor TFilterObservable<T>.Create(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FSource := ASource;
  FPredicate := APredicate;
end;

function TFilterObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TFilterObserver<T>.Create(AObserver, FPredicate));
end;

constructor TTakeObservable<T>.Create(const ASource: ISubscribable<T>;
  const ACount: Integer);
begin
  inherited Create;
  FSource := ASource;
  FCount := ACount;
end;

function TTakeObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TTakeObserver<T>.Create(AObserver, FCount));
end;

constructor TSkipObservable<T>.Create(const ASource: ISubscribable<T>;
  const ACount: Integer);
begin
  inherited Create;
  FSource := ASource;
  FCount := ACount;
end;

function TSkipObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TSkipObserver<T>.Create(AObserver, FCount));
end;

constructor TTakeWhileObservable<T>.Create(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FSource := ASource;
  FPredicate := APredicate;
end;

function TTakeWhileObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TTakeWhileObserver<T>.Create(AObserver, FPredicate));
end;

constructor TSkipWhileObservable<T>.Create(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FSource := ASource;
  FPredicate := APredicate;
end;

function TSkipWhileObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TSkipWhileObserver<T>.Create(AObserver, FPredicate));
end;

constructor TDistinctObservable<T>.Create(const ASource: ISubscribable<T>;
  const AEquals: TEquality<T>);
begin
  inherited Create;
  FSource := ASource;
  FEquals := AEquals;
end;

function TDistinctObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TDistinctObserver<T>.Create(AObserver, FEquals));
end;

{ Cross-type operator }

constructor TMapObservable<T, U>.Create(const ASource: ISubscribable<T>;
  const AMapper: TMapper<T, U>);
begin
  inherited Create;
  FSource := ASource;
  FMapper := AMapper;
end;

function TMapObservable<T, U>.Subscribe(const AObserver: IObserver<U>): ISubscription;
begin
  Result := FSource.Subscribe(TMapObserver<T, U>.Create(AObserver, FMapper));
end;

{ Sources (free functions) }

function Just<T>(const AValue: T): ISubscribable<T>;
begin
  Result := TJustObservable<T>.Create(AValue);
end;

function FromArray<T>(const AValues: TArray<T>): ISubscribable<T>;
begin
  Result := TFromArrayObservable<T>.Create(AValues);
end;

function Range(AStart, ACount: Integer): ISubscribable<Integer>;
begin
  Result := TRangeObservable.Create(AStart, ACount);
end;

function Empty<T>: ISubscribable<T>;
begin
  Result := TEmptyObservable<T>.Create;
end;

function ThrowError<T>(const AError: Exception): ISubscribable<T>;
begin
  Result := TThrowObservable<T>.Create(AError);
end;

function Defer<T>(const AFactory: TDeferFactory<T>): ISubscribable<T>;
begin
  Result := TDeferObservable<T>.Create(AFactory);
end;

{ Operators (free functions of a source) }

function Map<T, U>(const ASource: ISubscribable<T>;
  const AMapper: TMapper<T, U>): ISubscribable<U>;
begin
  Result := TMapObservable<T, U>.Create(ASource, AMapper);
end;

function Scan<T>(const ASource: ISubscribable<T>; const ASeed: T;
  const AAccumulator: TAccumulator<T>): ISubscribable<T>;
begin
  Result := TScanObservable<T>.Create(ASource, ASeed, AAccumulator);
end;

function Filter<T>(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>): ISubscribable<T>;
begin
  Result := TFilterObservable<T>.Create(ASource, APredicate);
end;

function Take<T>(const ASource: ISubscribable<T>;
  const ACount: Integer): ISubscribable<T>;
begin
  Result := TTakeObservable<T>.Create(ASource, ACount);
end;

function Skip<T>(const ASource: ISubscribable<T>;
  const ACount: Integer): ISubscribable<T>;
begin
  Result := TSkipObservable<T>.Create(ASource, ACount);
end;

function TakeWhile<T>(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>): ISubscribable<T>;
begin
  Result := TTakeWhileObservable<T>.Create(ASource, APredicate);
end;

function SkipWhile<T>(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>): ISubscribable<T>;
begin
  Result := TSkipWhileObservable<T>.Create(ASource, APredicate);
end;

function DistinctUntilChanged<T>(const ASource: ISubscribable<T>;
  const AEquals: TEquality<T>): ISubscribable<T>;
begin
  Result := TDistinctObservable<T>.Create(ASource, AEquals);
end;

function First<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
begin
  Result := TTakeObservable<T>.Create(ASource, 1);
end;

function ElementAt<T>(const ASource: ISubscribable<T>;
  const AIndex: Integer): ISubscribable<T>;
begin
  Result := TTakeObservable<T>.Create(TSkipObservable<T>.Create(ASource, AIndex), 1);
end;

function Merge<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;
begin
  Result := TMergeObservable<T>.Create(ASources);
end;

function Concat<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;
begin
  Result := TConcatObservable<T>.Create(ASources);
end;

function MergeMap<T, U>(const ASource: ISubscribable<T>;
  const AProject: TStreamMapper<T, U>): ISubscribable<U>;
begin
  Result := TFlattenObservable<T, U>.Create(ASource, AProject, fmMerge);
end;

function SwitchMap<T, U>(const ASource: ISubscribable<T>;
  const AProject: TStreamMapper<T, U>): ISubscribable<U>;
begin
  Result := TFlattenObservable<T, U>.Create(ASource, AProject, fmSwitch);
end;

function ConcatMap<T, U>(const ASource: ISubscribable<T>;
  const AProject: TStreamMapper<T, U>): ISubscribable<U>;
begin
  Result := TFlattenObservable<T, U>.Create(ASource, AProject, fmConcat);
end;

function ExhaustMap<T, U>(const ASource: ISubscribable<T>;
  const AProject: TStreamMapper<T, U>): ISubscribable<U>;
begin
  Result := TFlattenObservable<T, U>.Create(ASource, AProject, fmExhaust);
end;

function Expand<T>(const ASource: ISubscribable<T>;
  const AProject: TStreamMapper<T, T>): ISubscribable<T>;
begin
  Result := TExpandObservable<T>.Create(ASource, AProject);
end;

function Zip<T, U, V>(const ALeft: ISubscribable<T>;
  const ARight: ISubscribable<U>;
  const ACombine: TCombiner<T, U, V>): ISubscribable<V>;
begin
  Result := TZipObservable<T, U, V>.Create(ALeft, ARight, ACombine);
end;

function Reduce<T, A>(const ASource: ISubscribable<T>; const ASeed: A;
  const AReducer: TReducer<T, A>): ISubscribable<A>;
begin
  Result := TReduceObservable<T, A>.Create(ASource, ASeed, AReducer);
end;

function Pairwise<T, U>(const ASource: ISubscribable<T>;
  const APair: TPairMapper<T, U>): ISubscribable<U>;
begin
  Result := TPairwiseObservable<T, U>.Create(ASource, APair);
end;

{ Curried operator factories }

function FilterOp<T>(const APredicate: TPredicate<T>): IOperator<T>;
begin
  Result := TFilterOperator<T>.Create(APredicate);
end;

function TakeOp<T>(const ACount: Integer): IOperator<T>;
begin
  Result := TTakeOperator<T>.Create(ACount);
end;

function SkipOp<T>(const ACount: Integer): IOperator<T>;
begin
  Result := TSkipOperator<T>.Create(ACount);
end;

function TakeWhileOp<T>(const APredicate: TPredicate<T>): IOperator<T>;
begin
  Result := TTakeWhileOperator<T>.Create(APredicate);
end;

function SkipWhileOp<T>(const APredicate: TPredicate<T>): IOperator<T>;
begin
  Result := TSkipWhileOperator<T>.Create(APredicate);
end;

function DistinctUntilChangedOp<T>(const AEquals: TEquality<T>): IOperator<T>;
begin
  Result := TDistinctOperator<T>.Create(AEquals);
end;

function FirstOp<T>: IOperator<T>;
begin
  Result := TFirstOperator<T>.Create;
end;

function ElementAtOp<T>(const AIndex: Integer): IOperator<T>;
begin
  Result := TElementAtOperator<T>.Create(AIndex);
end;

{ Pipe }

function Pipe<T>(const A: ISubscribable<T>;
  const AOps: TArray<IOperator<T> >): ISubscribable<T>;
var
  I: Integer;
begin
  Result := A;
  for I := 0 to High(AOps) do
    Result := AOps[I].Apply(Result);
end;

{ Operator classes }

constructor TFilterOperator<T>.Create(const APredicate: TPredicate<T>);
begin
  inherited Create;
  FPredicate := APredicate;
end;

function TFilterOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := Filter<T>(A, FPredicate);
end;

constructor TTakeOperator<T>.Create(const ACount: Integer);
begin
  inherited Create;
  FCount := ACount;
end;

function TTakeOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := Take<T>(A, FCount);
end;

constructor TSkipOperator<T>.Create(const ACount: Integer);
begin
  inherited Create;
  FCount := ACount;
end;

function TSkipOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := Skip<T>(A, FCount);
end;

constructor TTakeWhileOperator<T>.Create(const APredicate: TPredicate<T>);
begin
  inherited Create;
  FPredicate := APredicate;
end;

function TTakeWhileOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := TakeWhile<T>(A, FPredicate);
end;

constructor TSkipWhileOperator<T>.Create(const APredicate: TPredicate<T>);
begin
  inherited Create;
  FPredicate := APredicate;
end;

function TSkipWhileOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := SkipWhile<T>(A, FPredicate);
end;

constructor TDistinctOperator<T>.Create(const AEquals: TEquality<T>);
begin
  inherited Create;
  FEquals := AEquals;
end;

function TDistinctOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := DistinctUntilChanged<T>(A, FEquals);
end;

function TFirstOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := First<T>(A);
end;

constructor TElementAtOperator<T>.Create(const AIndex: Integer);
begin
  inherited Create;
  FIndex := AIndex;
end;

function TElementAtOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := ElementAt<T>(A, FIndex);
end;

{ TMergeObserver<T> }

constructor TMergeObserver<T>.Create(const ADown: IObserver<T>);
begin
  inherited Create;
  FDown := ADown;
  FLock := TCriticalSection.Create;
  FRemaining := 0;
  FSourceDone := False;
end;

destructor TMergeObserver<T>.Destroy;
begin
  FLock.Free;
  inherited;
end;

procedure TMergeObserver<T>.AddInner;
begin
  FLock.Acquire;
  try
    Inc(FRemaining);
  finally
    FLock.Release;
  end;
end;

procedure TMergeObserver<T>.SourceCompleted;
begin
  FLock.Acquire;
  try
    FSourceDone := True;
  finally
    FLock.Release;
  end;
end;

procedure TMergeObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TMergeObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TMergeObserver<T>.OnComplete;
var
  Done: Boolean;
begin
  FLock.Acquire;
  try
    Dec(FRemaining);
    Done := FSourceDone and (FRemaining = 0);
  finally
    FLock.Release;
  end;
  if Done then
    FDown.OnComplete;
end;

procedure TMergeObserver<T>.Unsubscribe;
begin
  FSourceDone := True;
  FRemaining := 0;
end;

function TMergeObserver<T>.Closed: Boolean;
begin
  Result := FSourceDone and (FRemaining = 0);
end;

{ TMergeObservable<T> }

constructor TMergeObservable<T>.Create(const ASources: TArray<ISubscribable<T>>);
begin
  inherited Create;
  FSources := ASources;
end;

function TMergeObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Coord: TMergeObserver<T>;
  I: Integer;
begin
  Coord := TMergeObserver<T>.Create(AObserver);
  { Hold the coordinator through the interface Result before subscribing: a
    synchronous source completes and drops its reference during its own
    Subscribe, which would otherwise free the coordinator before this method
    returns. }
  Result := Coord;
  { Count every source BEFORE subscribing any: a synchronous source completes
    during its own Subscribe, so counting afterwards would complete downstream
    early. }
  for I := 0 to High(FSources) do
    Coord.AddInner;
  Coord.SourceCompleted;
  for I := 0 to High(FSources) do
    FSources[I].Subscribe(Coord);
end;

{ TConcatObservable<T> }

constructor TConcatObservable<T>.Create(const ASources: TArray<ISubscribable<T>>);
begin
  inherited Create;
  FSources := ASources;
end;

function TConcatObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Coord: TConcatObserver<T>;
begin
  Coord := TConcatObserver<T>.Create(AObserver, FSources);
  { Hold via Result before the synchronous sources run. }
  Result := Coord;
  Coord.SubscribeNext;
end;

{ TConcatObserver<T> }

constructor TConcatObserver<T>.Create(const ADown: IObserver<T>;
  const ASources: TArray<ISubscribable<T>>);
begin
  inherited Create;
  FDown := ADown;
  FSources := ASources;
  FIndex := 0;
  FDone := False;
end;

procedure TConcatObserver<T>.SubscribeNext;
var
  Obs: IObserver<T>;
begin
  if FDone then
    Exit;
  if FIndex > High(FSources) then
  begin
    FDone := True;
    FDown.OnComplete;
    Exit;
  end;
  Obs := TObserver<T>.Create(
    procedure(const V: T) begin FDown.OnNext(V); end,
    procedure(const E: Exception) begin FDown.OnError(E); end,
    procedure
    begin
      Inc(FIndex);
      SubscribeNext;
    end);
  FSources[FIndex].Subscribe(Obs);
end;

procedure TConcatObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TConcatObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TConcatObserver<T>.OnComplete;
begin
  if not FDone then
  begin
    FDone := True;
    FDown.OnComplete;
  end;
end;

procedure TConcatObserver<T>.Unsubscribe;
begin
  FDone := True;
end;

function TConcatObserver<T>.Closed: Boolean;
begin
  Result := FDone;
end;

{ TFlattenObserver<T,U> }

constructor TFlattenObserver<T, U>.Create(const ADown: IObserver<U>;
  const AProject: TStreamMapper<T, U>; const AMode: TFlattenMode);
begin
  inherited Create;
  FDown := ADown;
  FProject := AProject;
  FMode := AMode;
  FLock := TCriticalSection.Create;
  FSourceDone := False;
  FActive := 0;
  FCurrent := nil;
  FQueue := nil;
  FRunning := False;
end;

destructor TFlattenObserver<T, U>.Destroy;
begin
  FLock.Free;
  inherited;
end;

procedure TFlattenObserver<T, U>.InnerNext(const AValue: U);
begin
  FDown.OnNext(AValue);
end;

procedure TFlattenObserver<T, U>.InnerDone;
var
  Done: Boolean;
begin
  FLock.Acquire;
  try
    Dec(FActive);
    { Clear the concat guard here, not only in DrainConcat: an inner that
      completes synchronously (the common case for this library) returns before
      the queue is drained, so without this the next queued inner never starts
      and the stream stalls after the first one. }
    FRunning := False;
    Done := FSourceDone and (FActive = 0) and (Length(FQueue) = 0);
  finally
    FLock.Release;
  end;
  if Done then
    FDown.OnComplete
  else if FMode = fmConcat then
    DrainConcat;
end;

procedure TFlattenObserver<T, U>.SubscribeInner(const AInner: ISubscribable<U>);
var
  Obs: IObserver<U>;
begin
  FLock.Acquire;
  try
    Inc(FActive);
  finally
    FLock.Release;
  end;
  Obs := TObserver<U>.Create(
    procedure(const V: U) begin InnerNext(V); end,
    procedure(const E: Exception) begin FDown.OnError(E); end,
    procedure begin InnerDone; end);
  { The inner subscription is dropped; this library drives synchronous sources.
    A long-lived inner would need it retained for teardown. }
  AInner.Subscribe(Obs);
end;

procedure TFlattenObserver<T, U>.DrainConcat;
var
  Next: ISubscribable<U>;
  More: Boolean;
begin
  More := False;
  FLock.Acquire;
  try
    if (not FRunning) and (Length(FQueue) > 0) then
    begin
      Next := FQueue[0];
      FQueue := Copy(FQueue, 1, Length(FQueue) - 1);
      FRunning := True;
      More := True;
    end;
  finally
    FLock.Release;
  end;
  if More then
    SubscribeInner(Next);
end;

procedure TFlattenObserver<T, U>.OnNext(const AValue: T);
var
  Inner: ISubscribable<U>;
  Busy: Boolean;
begin
  { The exhaust rule: while an inner is in flight, a new source value is
    ignored outright - the projection is not even called (matching RxJS, so a
    projection with a side effect does not run for a dropped value). }
  if FMode = fmExhaust then
  begin
    FLock.Acquire;
    try
      Busy := FActive > 0;
    finally
      FLock.Release;
    end;
    if Busy then
      Exit;
  end;
  Inner := FProject(AValue);
  case FMode of
    fmSwitch:
      begin
        if FCurrent <> nil then
          FCurrent.Unsubscribe;
        { Count the inner before subscribing: a synchronous inner completes
          during Subscribe, so the count must be up first. (An async inner that
          is cancelled mid-flight is not decremented; the library drives
          synchronous sources, so inners settle before the next value.) }
        FLock.Acquire;
        try
          Inc(FActive);
        finally
          FLock.Release;
        end;
        FCurrent := Inner.Subscribe(TObserver<U>.Create(
          procedure(const V: U) begin InnerNext(V); end,
          procedure(const E: Exception) begin FDown.OnError(E); end,
          procedure begin InnerDone; end));
      end;
    fmConcat:
      begin
        FLock.Acquire;
        try
          SetLength(FQueue, Length(FQueue) + 1);
          FQueue[High(FQueue)] := Inner;
        finally
          FLock.Release;
        end;
        DrainConcat;
      end;
  else
    SubscribeInner(Inner);
  end;
end;

procedure TFlattenObserver<T, U>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TFlattenObserver<T, U>.OnComplete;
var
  Done: Boolean;
begin
  FLock.Acquire;
  try
    FSourceDone := True;
    Done := (FActive = 0) and (Length(FQueue) = 0);
  finally
    FLock.Release;
  end;
  if Done then
    FDown.OnComplete;
end;

{ TFlattenObservable<T,U> }

constructor TFlattenObservable<T, U>.Create(const ASource: ISubscribable<T>;
  const AProject: TStreamMapper<T, U>; const AMode: TFlattenMode);
begin
  inherited Create;
  FSource := ASource;
  FProject := AProject;
  FMode := AMode;
end;

function TFlattenObservable<T, U>.Subscribe(const AObserver: IObserver<U>): ISubscription;
begin
  Result := FSource.Subscribe(TFlattenObserver<T, U>.Create(AObserver, FProject, FMode));
end;

{ TExpandObserver<T> }

constructor TExpandObserver<T>.Create(const ADown: IObserver<T>;
  const AProject: TStreamMapper<T, T>);
begin
  inherited Create;
  FDown := ADown;
  FProject := AProject;
  FLock := TCriticalSection.Create;
  FSourceDone := False;
  FActive := 0;
end;

destructor TExpandObserver<T>.Destroy;
begin
  FLock.Free;
  inherited;
end;

procedure TExpandObserver<T>.InnerNext(const AValue: T);
var
  Inner: ISubscribable<T>;
begin
  { Emit the value, then feed it back through the projection. Count the inner
    before subscribing: a synchronous inner completes during Subscribe. }
  FDown.OnNext(AValue);
  Inner := FProject(AValue);
  SubscribeInner(Inner);
end;

procedure TExpandObserver<T>.InnerDone;
var
  Done: Boolean;
begin
  FLock.Acquire;
  try
    Dec(FActive);
    Done := FSourceDone and (FActive = 0);
  finally
    FLock.Release;
  end;
  if Done then
    FDown.OnComplete;
end;

procedure TExpandObserver<T>.SubscribeInner(const AInner: ISubscribable<T>);
var
  Obs: IObserver<T>;
begin
  FLock.Acquire;
  try
    Inc(FActive);
  finally
    FLock.Release;
  end;
  Obs := TObserver<T>.Create(
    procedure(const V: T) begin InnerNext(V); end,
    procedure(const E: Exception) begin FDown.OnError(E); end,
    procedure begin InnerDone; end);
  AInner.Subscribe(Obs);
end;

procedure TExpandObserver<T>.OnNext(const AValue: T);
var
  Inner: ISubscribable<T>;
begin
  { Emit the source value, then expand it. }
  FDown.OnNext(AValue);
  Inner := FProject(AValue);
  SubscribeInner(Inner);
end;

procedure TExpandObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TExpandObserver<T>.OnComplete;
var
  Done: Boolean;
begin
  FLock.Acquire;
  try
    FSourceDone := True;
    Done := FActive = 0;
  finally
    FLock.Release;
  end;
  if Done then
    FDown.OnComplete;
end;

{ TExpandObservable<T> }

constructor TExpandObservable<T>.Create(const ASource: ISubscribable<T>;
  const AProject: TStreamMapper<T, T>);
begin
  inherited Create;
  FSource := ASource;
  FProject := AProject;
end;

function TExpandObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TExpandObserver<T>.Create(AObserver, FProject));
end;

{ TZipCoordinator<T,U,V> }

constructor TZipCoordinator<T, U, V>.Create(const ADown: IObserver<V>;
  const ACombine: TCombiner<T, U, V>);
begin
  inherited Create;
  FDown := ADown;
  FCombine := ACombine;
  FLeft := nil;
  FRight := nil;
  FLeftDone := False;
  FRightDone := False;
  FClosed := False;
end;

procedure TZipCoordinator<T, U, V>.TryEmit;
begin
  while (Length(FLeft) > 0) and (Length(FRight) > 0) do
  begin
    FDown.OnNext(FCombine(FLeft[0], FRight[0]));
    FLeft := Copy(FLeft, 1, Length(FLeft) - 1);
    FRight := Copy(FRight, 1, Length(FRight) - 1);
  end;
  { A side that is done can never supply another value; the zip completes once
    BOTH sides are done (a value buffered on the still-live side has no partner).
    Requiring both avoids completing early when a synchronous source drains
    before the other side has even subscribed. }
  if FLeftDone and FRightDone and (not FClosed) then
  begin
    FClosed := True;
    FDown.OnComplete;
  end;
end;

procedure TZipCoordinator<T, U, V>.PushLeft(const AValue: T);
begin
  if FClosed then
    Exit;
  SetLength(FLeft, Length(FLeft) + 1);
  FLeft[High(FLeft)] := AValue;
  TryEmit;
end;

procedure TZipCoordinator<T, U, V>.PushRight(const AValue: U);
begin
  if FClosed then
    Exit;
  SetLength(FRight, Length(FRight) + 1);
  FRight[High(FRight)] := AValue;
  TryEmit;
end;

procedure TZipCoordinator<T, U, V>.LeftDone;
begin
  FLeftDone := True;
  TryEmit;
end;

procedure TZipCoordinator<T, U, V>.RightDone;
begin
  FRightDone := True;
  TryEmit;
end;

procedure TZipCoordinator<T, U, V>.Unsubscribe;
begin
  FClosed := True;
end;

function TZipCoordinator<T, U, V>.Closed: Boolean;
begin
  Result := FClosed;
end;

{ TZipLeftObserver<T,U,V> }

constructor TZipLeftObserver<T, U, V>.Create(const ACoord: TZipCoordinator<T, U, V>);
begin
  inherited Create;
  FCoord := ACoord;
end;

procedure TZipLeftObserver<T, U, V>.OnNext(const AValue: T);
begin
  FCoord.PushLeft(AValue);
end;

procedure TZipLeftObserver<T, U, V>.OnError(const AError: Exception);
begin
  AError.Free;
end;

procedure TZipLeftObserver<T, U, V>.OnComplete;
begin
  FCoord.LeftDone;
end;

{ TZipRightObserver<T,U,V> }

constructor TZipRightObserver<T, U, V>.Create(const ACoord: TZipCoordinator<T, U, V>);
begin
  inherited Create;
  FCoord := ACoord;
end;

procedure TZipRightObserver<T, U, V>.OnNext(const AValue: U);
begin
  FCoord.PushRight(AValue);
end;

procedure TZipRightObserver<T, U, V>.OnError(const AError: Exception);
begin
  AError.Free;
end;

procedure TZipRightObserver<T, U, V>.OnComplete;
begin
  FCoord.RightDone;
end;

{ TZipObservable<T,U,V> }

constructor TZipObservable<T, U, V>.Create(const ALeft: ISubscribable<T>;
  const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>);
begin
  inherited Create;
  FLeft := ALeft;
  FRight := ARight;
  FCombine := ACombine;
end;

function TZipObservable<T, U, V>.Subscribe(const AObserver: IObserver<V>): ISubscription;
var
  Zip: TZipCoordinator<T, U, V>;
begin
  Zip := TZipCoordinator<T, U, V>.Create(AObserver, FCombine);
  FLeft.Subscribe(TZipLeftObserver<T, U, V>.Create(Zip));
  FRight.Subscribe(TZipRightObserver<T, U, V>.Create(Zip));
  Result := Zip;
end;

{ TWithLatestCoordinator<T,U,V> }

constructor TWithLatestCoordinator<T, U, V>.Create(const ADown: IObserver<V>;
  const ACombine: TCombiner<T, U, V>);
begin
  inherited Create;
  FDown := ADown;
  FCombine := ACombine;
  FHasLatest := False;
  FClosed := False;
end;

procedure TWithLatestCoordinator<T, U, V>.PushLeft(const AValue: T);
begin
  { Emit only once a right value has been seen; otherwise the left value has no
    partner and is dropped. }
  if FClosed or (not FHasLatest) then
    Exit;
  FDown.OnNext(FCombine(AValue, FLatest));
end;

procedure TWithLatestCoordinator<T, U, V>.PushRight(const AValue: U);
begin
  if FClosed then
    Exit;
  FLatest := AValue;
  FHasLatest := True;
end;

procedure TWithLatestCoordinator<T, U, V>.RightDone;
begin
  { The right side is only a supplier; its completion does not complete the
    result (the left drives it). }
end;

procedure TWithLatestCoordinator<T, U, V>.Unsubscribe;
begin
  FClosed := True;
end;

function TWithLatestCoordinator<T, U, V>.Closed: Boolean;
begin
  Result := FClosed;
end;

{ TWithLatestLeftObserver<T,U,V> }

constructor TWithLatestLeftObserver<T, U, V>.Create(
  const ACoord: TWithLatestCoordinator<T, U, V>);
begin
  inherited Create;
  FCoord := ACoord;
end;

procedure TWithLatestLeftObserver<T, U, V>.OnNext(const AValue: T);
begin
  FCoord.PushLeft(AValue);
end;

procedure TWithLatestLeftObserver<T, U, V>.OnError(const AError: Exception);
begin
  FCoord.FDown.OnError(AError);
end;

procedure TWithLatestLeftObserver<T, U, V>.OnComplete;
begin
  FCoord.FDown.OnComplete;
end;

{ TWithLatestRightObserver<T,U,V> }

constructor TWithLatestRightObserver<T, U, V>.Create(
  const ACoord: TWithLatestCoordinator<T, U, V>);
begin
  inherited Create;
  FCoord := ACoord;
end;

procedure TWithLatestRightObserver<T, U, V>.OnNext(const AValue: U);
begin
  FCoord.PushRight(AValue);
end;

procedure TWithLatestRightObserver<T, U, V>.OnError(const AError: Exception);
begin
  FCoord.FDown.OnError(AError);
end;

procedure TWithLatestRightObserver<T, U, V>.OnComplete;
begin
  FCoord.RightDone;
end;

{ TWithLatestObservable<T,U,V> }

constructor TWithLatestObservable<T, U, V>.Create(const ALeft: ISubscribable<T>;
  const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>);
begin
  inherited Create;
  FLeft := ALeft;
  FRight := ARight;
  FCombine := ACombine;
end;

function TWithLatestObservable<T, U, V>.Subscribe(
  const AObserver: IObserver<V>): ISubscription;
var
  C: TWithLatestCoordinator<T, U, V>;
begin
  C := TWithLatestCoordinator<T, U, V>.Create(AObserver, FCombine);
  Result := C;
  { Subscribe the right side FIRST so its latest value is available before the
    (possibly synchronous) left side emits. }
  FRight.Subscribe(TWithLatestRightObserver<T, U, V>.Create(C));
  FLeft.Subscribe(TWithLatestLeftObserver<T, U, V>.Create(C));
end;

{ TReduceObserver<T,A> }

constructor TReduceObserver<T, A>.Create(const ADown: IObserver<A>; const ASeed: A;
  const AReducer: TReducer<T, A>);
begin
  inherited Create;
  FDown := ADown;
  FAcc := ASeed;
  FReducer := AReducer;
end;

procedure TReduceObserver<T, A>.OnNext(const AValue: T);
begin
  FAcc := FReducer(FAcc, AValue);
end;

procedure TReduceObserver<T, A>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TReduceObserver<T, A>.OnComplete;
begin
  FDown.OnNext(FAcc);
  FDown.OnComplete;
end;

{ TReduceObservable<T,A> }

constructor TReduceObservable<T, A>.Create(const ASource: ISubscribable<T>;
  const ASeed: A; const AReducer: TReducer<T, A>);
begin
  inherited Create;
  FSource := ASource;
  FSeed := ASeed;
  FReducer := AReducer;
end;

function TReduceObservable<T, A>.Subscribe(const AObserver: IObserver<A>): ISubscription;
begin
  Result := FSource.Subscribe(TReduceObserver<T, A>.Create(AObserver, FSeed, FReducer));
end;

{ TPairwiseObserver<T,U> }

constructor TPairwiseObserver<T, U>.Create(const ADown: IObserver<U>;
  const APair: TPairMapper<T, U>);
begin
  inherited Create;
  FDown := ADown;
  FPair := APair;
  FHasPrev := False;
end;

procedure TPairwiseObserver<T, U>.OnNext(const AValue: T);
begin
  if FHasPrev then
    FDown.OnNext(FPair(FPrev, AValue));
  FPrev := AValue;
  FHasPrev := True;
end;

procedure TPairwiseObserver<T, U>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TPairwiseObserver<T, U>.OnComplete;
begin
  FDown.OnComplete;
end;

{ TPairwiseObservable<T,U> }

constructor TPairwiseObservable<T, U>.Create(const ASource: ISubscribable<T>;
  const APair: TPairMapper<T, U>);
begin
  inherited Create;
  FSource := ASource;
  FPair := APair;
end;

function TPairwiseObservable<T, U>.Subscribe(const AObserver: IObserver<U>): ISubscription;
begin
  Result := FSource.Subscribe(TPairwiseObserver<T, U>.Create(AObserver, FPair));
end;

{ TTapObserver<T> }

constructor TTapObserver<T>.Create(const ADown: IObserver<T>; const AAction: TAction<T>);
begin
  inherited Create;
  FDown := ADown;
  FAction := AAction;
end;

procedure TTapObserver<T>.OnNext(const AValue: T);
begin
  FAction(AValue);
  FDown.OnNext(AValue);
end;

procedure TTapObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TTapObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

{ TIgnoreObserver<T> }

constructor TIgnoreObserver<T>.Create(const ADown: IObserver<T>);
begin
  inherited Create;
  FDown := ADown;
end;
procedure TIgnoreObserver<T>.OnNext(const AValue: T);
begin
  { dropped }
end;

procedure TIgnoreObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TIgnoreObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

{ TTapObservable<T> }

constructor TTapObservable<T>.Create(const ASource: ISubscribable<T>; const AAction: TAction<T>);
begin
  inherited Create;
  FSource := ASource;
  FAction := AAction;
end;

function TTapObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TTapObserver<T>.Create(AObserver, FAction));
end;

{ TIgnoreObservable<T> }

constructor TIgnoreObservable<T>.Create(const ASource: ISubscribable<T>);
begin
  inherited Create;
  FSource := ASource;
end;

function TIgnoreObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TIgnoreObserver<T>.Create(AObserver));
end;

{ TStartWithObservable<T> }

constructor TStartWithObservable<T>.Create(const ASource: ISubscribable<T>; const AValue: T);
begin
  inherited Create;
  FSource := ASource;
  FValue := AValue;
end;

function TStartWithObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  AObserver.OnNext(FValue);
  Result := FSource.Subscribe(AObserver);
end;

{ TEndWithObserver<T> }

constructor TEndWithObserver<T>.Create(const ADown: IObserver<T>; const AValue: T);
begin
  inherited Create;
  FDown := ADown;
  FValue := AValue;
end;

procedure TEndWithObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TEndWithObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TEndWithObserver<T>.OnComplete;
begin
  FDown.OnNext(FValue);
  FDown.OnComplete;
end;

{ TEndWithObservable<T> }

constructor TEndWithObservable<T>.Create(const ASource: ISubscribable<T>; const AValue: T);
begin
  inherited Create;
  FSource := ASource;
  FValue := AValue;
end;

function TEndWithObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TEndWithObserver<T>.Create(AObserver, FValue));
end;

{ TDistinctAllObserver<T> }

constructor TDistinctAllObserver<T>.Create(const ADown: IObserver<T>;
  const AEquals: TEquality<T>);
begin
  inherited Create;
  FDown := ADown;
  FEquals := AEquals;
  FSeen := nil;
end;

procedure TDistinctAllObserver<T>.OnNext(const AValue: T);
var
  I: Integer;
begin
  for I := 0 to High(FSeen) do
    if FEquals(FSeen[I], AValue) then
      Exit;
  SetLength(FSeen, Length(FSeen) + 1);
  FSeen[High(FSeen)] := AValue;
  FDown.OnNext(AValue);
end;

procedure TDistinctAllObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TDistinctAllObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

{ TDistinctAllObservable<T> }

constructor TDistinctAllObservable<T>.Create(const ASource: ISubscribable<T>;
  const AEquals: TEquality<T>);
begin
  inherited Create;
  FSource := ASource;
  FEquals := AEquals;
end;

function TDistinctAllObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TDistinctAllObserver<T>.Create(AObserver, FEquals));
end;

{ TLastObserver<T> }

constructor TLastObserver<T>.Create(const ADown: IObserver<T>);
begin
  inherited Create;
  FDown := ADown;
  FHas := False;
end;

procedure TLastObserver<T>.OnNext(const AValue: T);
begin
  FLast := AValue;
  FHas := True;
end;

procedure TLastObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TLastObserver<T>.OnComplete;
begin
  if FHas then
    FDown.OnNext(FLast);
  FDown.OnComplete;
end;

{ TLastObservable<T> }

constructor TLastObservable<T>.Create(const ASource: ISubscribable<T>);
begin
  inherited Create;
  FSource := ASource;
end;

function TLastObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TLastObserver<T>.Create(AObserver));
end;

{ TSingleObserver<T> }

constructor TSingleObserver<T>.Create(const ADown: IObserver<T>);
begin
  inherited Create;
  FDown := ADown;
  FHas := False;
  FClosed := False;
end;

procedure TSingleObserver<T>.OnNext(const AValue: T);
begin
  if FClosed then
    Exit;
  if FHas then
  begin
    { A second value means the source is not "single": error at once. }
    FClosed := True;
    FDown.OnError(Exception.Create('sequence contains more than one element'));
    Exit;
  end;
  FValue := AValue;
  FHas := True;
end;

procedure TSingleObserver<T>.OnError(const AError: Exception);
begin
  if FClosed then
  begin
    AError.Free;
    Exit;
  end;
  FClosed := True;
  FDown.OnError(AError);
end;

procedure TSingleObserver<T>.OnComplete;
begin
  if FClosed then
    Exit;
  FClosed := True;
  if FHas then
  begin
    FDown.OnNext(FValue);
    FDown.OnComplete;
  end
  else
    FDown.OnError(Exception.Create('sequence contains no elements'));
end;

{ TSingleObservable<T> }

constructor TSingleObservable<T>.Create(const ASource: ISubscribable<T>);
begin
  inherited Create;
  FSource := ASource;
end;

function TSingleObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TSingleObserver<T>.Create(AObserver));
end;

{ TCountObserver<T> }

constructor TCountObserver<T>.Create(const ADown: IObserver<Integer>);
begin
  inherited Create;
  FDown := ADown;
  FN := 0;
end;

procedure TCountObserver<T>.OnNext(const AValue: T);
begin
  Inc(FN);
end;

procedure TCountObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TCountObserver<T>.OnComplete;
begin
  FDown.OnNext(FN);
  FDown.OnComplete;
end;

{ TCountObservable<T> }

constructor TCountObservable<T>.Create(const ASource: ISubscribable<T>);
begin
  inherited Create;
  FSource := ASource;
end;

function TCountObservable<T>.Subscribe(const AObserver: IObserver<Integer>): ISubscription;
begin
  Result := FSource.Subscribe(TCountObserver<T>.Create(AObserver));
end;

{ TCatchObserver<T> }

constructor TCatchObserver<T>.Create(const ADown: IObserver<T>;
  const AHandler: TErrorMapper<T>);
begin
  inherited Create;
  FDown := ADown;
  FHandler := AHandler;
  FHandled := False;
end;

procedure TCatchObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TCatchObserver<T>.OnError(const AError: Exception);
var
  Fallback: ISubscribable<T>;
begin
  if FHandled then
  begin
    FDown.OnError(AError);
    Exit;
  end;
  FHandled := True;
  Fallback := FHandler(AError);
  Fallback.Subscribe(FDown);
end;

procedure TCatchObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

{ TCatchObservable<T> }

constructor TCatchObservable<T>.Create(const ASource: ISubscribable<T>;
  const AHandler: TErrorMapper<T>);
begin
  inherited Create;
  FSource := ASource;
  FHandler := AHandler;
end;

function TCatchObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TCatchObserver<T>.Create(AObserver, FHandler));
end;

{ TFinalizeObserver<T> }

constructor TFinalizeObserver<T>.Create(const ADown: IObserver<T>; const AAction: TAction0);
begin
  inherited Create;
  FDown := ADown;
  FAction := AAction;
  FRan := False;
end;

procedure TFinalizeObserver<T>.RunOnce;
begin
  if not FRan then
  begin
    FRan := True;
    if Assigned(FAction) then
      FAction();
  end;
end;

procedure TFinalizeObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TFinalizeObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
  RunOnce;
end;

procedure TFinalizeObserver<T>.OnComplete;
begin
  FDown.OnComplete;
  RunOnce;
end;

{ TFinalizeObservable<T> }

constructor TFinalizeObservable<T>.Create(const ASource: ISubscribable<T>;
  const AAction: TAction0);
begin
  inherited Create;
  FSource := ASource;
  FAction := AAction;
end;

function TFinalizeObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TFinalizeObserver<T>.Create(AObserver, FAction));
end;

{ TRetryObservable<T> }

constructor TRetryObservable<T>.Create(const ASource: ISubscribable<T>;
  const ACount: Integer);
begin
  inherited Create;
  FSource := ASource;
  FCount := ACount;
end;

function TRetryObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Obs: TRetryObserver<T>;
begin
  Obs := TRetryObserver<T>.Create(FSource, AObserver, FCount);
  Result := Obs;
  Obs.Start;
end;

{ TRetryObserver<T> }

constructor TRetryObserver<T>.Create(const ASource: ISubscribable<T>;
  const ADown: IObserver<T>; const ACount: Integer);
begin
  inherited Create;
  FSource := ASource;
  FDown := ADown;
  FLeft := ACount;
  FClosed := False;
end;

procedure TRetryObserver<T>.Start;
begin
  FSource.Subscribe(Self);
end;

procedure TRetryObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TRetryObserver<T>.OnError(const AError: Exception);
begin
  { Resubscribe on error until the count is spent. The intermediate error is
    dropped (the source owns it - ThrowError frees its error, and a well-behaved
    source must), so it is deliberately not freed here. }
  if FLeft > 0 then
  begin
    Dec(FLeft);
    FSource.Subscribe(Self);
  end
  else
    FDown.OnError(AError);
end;

procedure TRetryObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

procedure TRetryObserver<T>.Unsubscribe;
begin
  FClosed := True;
end;

function TRetryObserver<T>.Closed: Boolean;
begin
  Result := FClosed;
end;

{ TCombineLatestCoordinator<T,U,V> }

constructor TCombineLatestCoordinator<T, U, V>.Create(const ADown: IObserver<V>;
  const ACombine: TCombiner<T, U, V>);
begin
  inherited Create;
  FDown := ADown;
  FCombine := ACombine;
  FHasT := False;
  FHasU := False;
  FClosed := False;
  FTDone := False;
  FUDone := False;
end;

procedure TCombineLatestCoordinator<T, U, V>.TryEmit;
begin
  if FHasT and FHasU and (not FClosed) then
    FDown.OnNext(FCombine(FLastT, FLastU));
end;

procedure TCombineLatestCoordinator<T, U, V>.PushT(const AValue: T);
begin
  FLastT := AValue;
  FHasT := True;
  TryEmit;
end;

procedure TCombineLatestCoordinator<T, U, V>.PushU(const AValue: U);
begin
  FLastU := AValue;
  FHasU := True;
  TryEmit;
end;

procedure TCombineLatestCoordinator<T, U, V>.TDone;
begin
  FTDone := True;
  if FUDone and (not FClosed) then
  begin
    FClosed := True;
    FDown.OnComplete;
  end;
end;

procedure TCombineLatestCoordinator<T, U, V>.UDone;
begin
  FUDone := True;
  if FTDone and (not FClosed) then
  begin
    FClosed := True;
    FDown.OnComplete;
  end;
end;

procedure TCombineLatestCoordinator<T, U, V>.Unsubscribe;
begin
  FClosed := True;
end;

function TCombineLatestCoordinator<T, U, V>.Closed: Boolean;
begin
  Result := FClosed;
end;

{ TCLTObserverT<T,U,V> }

constructor TCLTObserverT<T, U, V>.Create(const AC: TCombineLatestCoordinator<T, U, V>);
begin
  inherited Create;
  FC := AC;
end;

procedure TCLTObserverT<T, U, V>.OnNext(const AValue: T);
begin
  FC.PushT(AValue);
end;

procedure TCLTObserverT<T, U, V>.OnError(const AError: Exception);
begin
  AError.Free;
end;

procedure TCLTObserverT<T, U, V>.OnComplete;
begin
  FC.TDone;
end;

{ TCLTObserverU<T,U,V> }

constructor TCLTObserverU<T, U, V>.Create(const AC: TCombineLatestCoordinator<T, U, V>);
begin
  inherited Create;
  FC := AC;
end;

procedure TCLTObserverU<T, U, V>.OnNext(const AValue: U);
begin
  FC.PushU(AValue);
end;

procedure TCLTObserverU<T, U, V>.OnError(const AError: Exception);
begin
  AError.Free;
end;

procedure TCLTObserverU<T, U, V>.OnComplete;
begin
  FC.UDone;
end;

{ TCombineLatestObservable<T,U,V> }

constructor TCombineLatestObservable<T, U, V>.Create(const ALeft: ISubscribable<T>;
  const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>);
begin
  inherited Create;
  FLeft := ALeft;
  FRight := ARight;
  FCombine := ACombine;
end;

function TCombineLatestObservable<T, U, V>.Subscribe(const AObserver: IObserver<V>): ISubscription;
var
  C: TCombineLatestCoordinator<T, U, V>;
begin
  C := TCombineLatestCoordinator<T, U, V>.Create(AObserver, FCombine);
  Result := C;
  FLeft.Subscribe(TCLTObserverT<T, U, V>.Create(C));
  FRight.Subscribe(TCLTObserverU<T, U, V>.Create(C));
end;

{ TMapOperator<T,U> }

constructor TMapOperator<T, U>.Create(const AMapper: TMapper<T, U>);
begin
  inherited Create;
  FMapper := AMapper;
end;

function TMapOperator<T, U>.Apply(const A: ISubscribable<T>): ISubscribable<U>;
begin
  Result := Map<T, U>(A, FMapper);
end;

{ TScanOperator<T> }

constructor TScanOperator<T>.Create(const ASeed: T; const AAccumulator: TAccumulator<T>);
begin
  inherited Create;
  FSeed := ASeed;
  FAccumulator := AAccumulator;
end;

function TScanOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := Scan<T>(A, FSeed, FAccumulator);
end;

{ TTapOperator<T> }

constructor TTapOperator<T>.Create(const AAction: TAction<T>);
begin
  inherited Create;
  FAction := AAction;
end;

function TTapOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := Tap<T>(A, FAction);
end;

{ TDistinctAllOperator<T> }

constructor TDistinctAllOperator<T>.Create(const AEquals: TEquality<T>);
begin
  inherited Create;
  FEquals := AEquals;
end;

function TDistinctAllOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := Distinct<T>(A, FEquals);
end;

{ TIgnoreOperator<T> }

function TIgnoreOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := IgnoreElements<T>(A);
end;

{ TLastOperator<T> }

function TLastOperator<T>.Apply(const A: ISubscribable<T>): ISubscribable<T>;
begin
  Result := Last<T>(A);
end;

{ The extra free-function operators }

function Tap<T>(const ASource: ISubscribable<T>; const AAction: TAction<T>): ISubscribable<T>;
begin
  Result := TTapObservable<T>.Create(ASource, AAction);
end;

function IgnoreElements<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
begin
  Result := TIgnoreObservable<T>.Create(ASource);
end;

function StartWith<T>(const ASource: ISubscribable<T>; const AValue: T): ISubscribable<T>;
begin
  Result := TStartWithObservable<T>.Create(ASource, AValue);
end;

function EndWith<T>(const ASource: ISubscribable<T>; const AValue: T): ISubscribable<T>;
begin
  Result := TEndWithObservable<T>.Create(ASource, AValue);
end;

function Distinct<T>(const ASource: ISubscribable<T>; const AEquals: TEquality<T>): ISubscribable<T>;
begin
  Result := TDistinctAllObservable<T>.Create(ASource, AEquals);
end;

function Last<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
begin
  Result := TLastObservable<T>.Create(ASource);
end;

function Single<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
begin
  Result := TSingleObservable<T>.Create(ASource);
end;

function Count<T>(const ASource: ISubscribable<T>): ISubscribable<Integer>;
begin
  Result := TCountObservable<T>.Create(ASource);
end;

function CatchError<T>(const ASource: ISubscribable<T>;
  const AHandler: TErrorMapper<T>): ISubscribable<T>;
begin
  Result := TCatchObservable<T>.Create(ASource, AHandler);
end;

function Finalize<T>(const ASource: ISubscribable<T>; const AAction: TAction0): ISubscribable<T>;
begin
  Result := TFinalizeObservable<T>.Create(ASource, AAction);
end;

function Retry<T>(const ASource: ISubscribable<T>; const ACount: Integer): ISubscribable<T>;
begin
  Result := TRetryObservable<T>.Create(ASource, ACount);
end;

function CombineLatest<T, U, V>(const ALeft: ISubscribable<T>;
  const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>): ISubscribable<V>;
begin
  Result := TCombineLatestObservable<T, U, V>.Create(ALeft, ARight, ACombine);
end;

function WithLatestFrom<T, U, V>(const ALeft: ISubscribable<T>;
  const ARight: ISubscribable<U>; const ACombine: TCombiner<T, U, V>): ISubscribable<V>;
begin
  Result := TWithLatestObservable<T, U, V>.Create(ALeft, ARight, ACombine);
end;

function Race<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;
var
  First: ISubscribable<T>;
begin
  { A synchronous approximation: the first source's values win, since a
    synchronous source completes before the next is subscribed. A true race
    needs the sources to overlap in time. }
  if Length(ASources) = 0 then
    Exit(Empty<T>);
  First := ASources[0];
  Result := First;
end;

function MapOp<T, U>(const AMapper: TMapper<T, U>): IMapOperator<T, U>;
begin
  Result := TMapOperator<T, U>.Create(AMapper);
end;

function ScanOp<T>(const ASeed: T; const AAccumulator: TAccumulator<T>): IOperator<T>;
begin
  Result := TScanOperator<T>.Create(ASeed, AAccumulator);
end;

function TapOp<T>(const AAction: TAction<T>): IOperator<T>;
begin
  Result := TTapOperator<T>.Create(AAction);
end;

function DistinctOp<T>(const AEquals: TEquality<T>): IOperator<T>;
begin
  Result := TDistinctAllOperator<T>.Create(AEquals);
end;

function IgnoreElementsOp<T>: IOperator<T>;
begin
  Result := TIgnoreOperator<T>.Create;
end;

function LastOp<T>: IOperator<T>;
begin
  Result := TLastOperator<T>.Create;
end;

{ TConnectableObservable<T> }

constructor TConnectableObservable<T>.Create(const ASource: ISubscribable<T>;
  const ASubject: ISubject<T>);
begin
  inherited Create;
  FSource := ASource;
  FSubject := ASubject;
  FLock := TCriticalSection.Create;
  FConnection := nil;
  FConnected := False;
end;

destructor TConnectableObservable<T>.Destroy;
begin
  FLock.Free;
  inherited;
end;

function TConnectableObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  { Attach to the shared subject; the source is not run until Connect. }
  Result := FSubject.Subscribe(AObserver);
end;

function TConnectableObservable<T>.Connect: ISubscription;
begin
  FLock.Acquire;
  try
    if FConnected then
      Exit(FConnection);
    FConnected := True;
  finally
    FLock.Release;
  end;
  { Subscribe the subject to the source: this runs the source once, feeding the
    subject, which fans out to every subscriber. }
  FConnection := FSource.Subscribe(FSubject);
  Result := FConnection;
end;

{ TSharedObservable<T> }

constructor TSharedObservable<T>.Create(const ASource: ISubscribable<T>;
  const AConnectable: IConnectableObservable<T>);
begin
  inherited Create;
  FSource := ASource;
  FConnectable := AConnectable;
  FLock := TCriticalSection.Create;
  FCount := 0;
  FConnection := nil;
end;

destructor TSharedObservable<T>.Destroy;
begin
  FLock.Free;
  inherited;
end;

function TSharedObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Count: Integer;
  Connect: Boolean;
begin
  FLock.Acquire;
  try
    Inc(FCount);
    Count := FCount;
    Connect := Count = 1;
  finally
    FLock.Release;
  end;
  { Attach to the subject FIRST, so a synchronous source's values reach this
    subscriber; then the first subscriber connects the source. }
  FConnectable.Subscribe(AObserver);
  if Connect then
    FConnection := FConnectable.Connect;
  { Wrap a teardown so the last unsubscribe drops the connection (ref-count), so
    a later subscriber re-connects a fresh run. }
  Result := TClosureSubscription.Create(
    procedure
    var
      Now: Integer;
    begin
      FLock.Acquire;
      try
        Dec(FCount);
        Now := FCount;
      finally
        FLock.Release;
      end;
      if Now = 0 then
      begin
        FConnection.Unsubscribe;
        FConnection := nil;
      end;
    end);
end;

{ Multicasting free functions }

function Multicast<T>(const ASource: ISubscribable<T>;
  const ASubject: ISubject<T>): IConnectableObservable<T>;
begin
  Result := TConnectableObservable<T>.Create(ASource, ASubject);
end;

function Publish<T>(const ASource: ISubscribable<T>): IConnectableObservable<T>;
begin
  Result := TConnectableObservable<T>.Create(ASource, TSubject<T>.Create);
end;

function Share<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
begin
  Result := TSharedObservable<T>.Create(ASource,
    TConnectableObservable<T>.Create(ASource, TSubject<T>.Create));
end;

function PublishReplay<T>(const ASource: ISubscribable<T>;
  const ABufferSize: Integer): IConnectableObservable<T>;
begin
  Result := TConnectableObservable<T>.Create(ASource,
    TReplaySubject<T>.Create(ABufferSize));
end;

function PublishLast<T>(const ASource: ISubscribable<T>): IConnectableObservable<T>;
begin
  Result := TConnectableObservable<T>.Create(ASource, TAsyncSubject<T>.Create);
end;

function PublishBehavior<T>(const ASource: ISubscribable<T>;
  const AInitial: T): IConnectableObservable<T>;
begin
  Result := TConnectableObservable<T>.Create(ASource,
    TBehaviorSubject<T>.Create(AInitial));
end;

function ShareReplay<T>(const ASource: ISubscribable<T>;
  const ABufferSize: Integer): ISubscribable<T>;
begin
  Result := TSharedObservable<T>.Create(ASource,
    TConnectableObservable<T>.Create(ASource, TReplaySubject<T>.Create(ABufferSize)));
end;

{ TRepeatObservable<T> }

constructor TRepeatObservable<T>.Create(const ASource: ISubscribable<T>;
  const ACount: Integer);
begin
  inherited Create;
  FSource := ASource;
  FCount := ACount;
end;

function TRepeatObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Obs: TRepeatObserver<T>;
begin
  Obs := TRepeatObserver<T>.Create(FSource, AObserver, FCount);
  Result := Obs;
  Obs.Start;
end;

{ TRepeatObserver<T> }

constructor TRepeatObserver<T>.Create(const ASource: ISubscribable<T>;
  const ADown: IObserver<T>; const ACount: Integer);
begin
  inherited Create;
  FSource := ASource;
  FDown := ADown;
  FLeft := ACount;
end;

procedure TRepeatObserver<T>.Start;
begin
  FSource.Subscribe(Self);
end;

procedure TRepeatObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TRepeatObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TRepeatObserver<T>.OnComplete;
begin
  { Resubscribe on completion, until the count is spent (0 = forever). }
  if (FLeft = 0) or (FLeft > 1) then
  begin
    if FLeft > 1 then
      Dec(FLeft);
    FSource.Subscribe(Self);
  end
  else
    FDown.OnComplete;
end;

procedure TRepeatObserver<T>.Unsubscribe;
begin
  FClosed := True;
end;

function TRepeatObserver<T>.Closed: Boolean;
begin
  Result := FClosed;
end;

{ TRetryWhenObservable<T> }

constructor TRetryWhenObservable<T>.Create(const ASource: ISubscribable<T>;
  const ADecider: TRetryDecider);
begin
  inherited Create;
  FSource := ASource;
  FDecider := ADecider;
end;

function TRetryWhenObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Obs: TRetryWhenObserver<T>;
begin
  Obs := TRetryWhenObserver<T>.Create(FSource, AObserver, FDecider);
  Result := Obs;
  Obs.Start;
end;

{ TRetryWhenObserver<T> }

constructor TRetryWhenObserver<T>.Create(const ASource: ISubscribable<T>;
  const ADown: IObserver<T>; const ADecider: TRetryDecider);
begin
  inherited Create;
  FSource := ASource;
  FDown := ADown;
  FDecider := ADecider;
  FAttempt := 0;
end;

procedure TRetryWhenObserver<T>.Start;
begin
  FSource.Subscribe(Self);
end;

procedure TRetryWhenObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TRetryWhenObserver<T>.OnError(const AError: Exception);
begin
  Inc(FAttempt);
  if FDecider(FAttempt, AError) then
    FSource.Subscribe(Self)
  else
    FDown.OnError(AError);
end;

procedure TRetryWhenObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

procedure TRetryWhenObserver<T>.Unsubscribe;
begin
  FClosed := True;
end;

function TRetryWhenObserver<T>.Closed: Boolean;
begin
  Result := FClosed;
end;

{ TThrowIfEmptyObserver<T> }

constructor TThrowIfEmptyObserver<T>.Create(const ADown: IObserver<T>);
begin
  inherited Create;
  FDown := ADown;
  FHas := False;
end;

procedure TThrowIfEmptyObserver<T>.OnNext(const AValue: T);
begin
  FHas := True;
  FDown.OnNext(AValue);
end;

procedure TThrowIfEmptyObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TThrowIfEmptyObserver<T>.OnComplete;
begin
  if not FHas then
    FDown.OnError(Exception.Create('no elements in sequence'))
  else
    FDown.OnComplete;
end;

constructor TThrowIfEmptyObservable<T>.Create(const ASource: ISubscribable<T>);
begin
  inherited Create;
  FSource := ASource;
end;

function TThrowIfEmptyObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TThrowIfEmptyObserver<T>.Create(AObserver));
end;

{ TDefaultIfEmptyObserver<T> }

constructor TDefaultIfEmptyObserver<T>.Create(const ADown: IObserver<T>;
  const ADefault: T);
begin
  inherited Create;
  FDown := ADown;
  FDefault := ADefault;
  FHas := False;
end;

procedure TDefaultIfEmptyObserver<T>.OnNext(const AValue: T);
begin
  FHas := True;
  FDown.OnNext(AValue);
end;

procedure TDefaultIfEmptyObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TDefaultIfEmptyObserver<T>.OnComplete;
begin
  if not FHas then
    FDown.OnNext(FDefault);
  FDown.OnComplete;
end;

constructor TDefaultIfEmptyObservable<T>.Create(const ASource: ISubscribable<T>;
  const ADefault: T);
begin
  inherited Create;
  FSource := ASource;
  FDefault := ADefault;
end;

function TDefaultIfEmptyObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TDefaultIfEmptyObserver<T>.Create(AObserver, FDefault));
end;

{ TEveryObserver<T> }

constructor TEveryObserver<T>.Create(const ADown: IObserver<Boolean>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FDown := ADown;
  FPredicate := APredicate;
  FAll := True;
end;

procedure TEveryObserver<T>.OnNext(const AValue: T);
begin
  if not FPredicate(AValue) then
    FAll := False;
end;

procedure TEveryObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TEveryObserver<T>.OnComplete;
begin
  FDown.OnNext(FAll);
  FDown.OnComplete;
end;

constructor TEveryObservable<T>.Create(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>);
begin
  inherited Create;
  FSource := ASource;
  FPredicate := APredicate;
end;

function TEveryObservable<T>.Subscribe(const AObserver: IObserver<Boolean>): ISubscription;
begin
  Result := FSource.Subscribe(TEveryObserver<T>.Create(AObserver, FPredicate));
end;

{ TIsEmptyObserver<T> }

constructor TIsEmptyObserver<T>.Create(const ADown: IObserver<Boolean>);
begin
  inherited Create;
  FDown := ADown;
  FSaw := False;
end;

procedure TIsEmptyObserver<T>.OnNext(const AValue: T);
begin
  FSaw := True;
end;

procedure TIsEmptyObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TIsEmptyObserver<T>.OnComplete;
begin
  FDown.OnNext(not FSaw);
  FDown.OnComplete;
end;

constructor TIsEmptyObservable<T>.Create(const ASource: ISubscribable<T>);
begin
  inherited Create;
  FSource := ASource;
end;

function TIsEmptyObservable<T>.Subscribe(const AObserver: IObserver<Boolean>): ISubscription;
begin
  Result := FSource.Subscribe(TIsEmptyObserver<T>.Create(AObserver));
end;

{ Materialize / Dematerialize }

constructor TMaterializeObserver<T>.Create(const ADown: IObserver<TNotification<T>>);
begin
  inherited Create;
  FDown := ADown;
end;

procedure TMaterializeObserver<T>.OnNext(const AValue: T);
var
  N: TNotification<T>;
begin
  N.Kind := nkNext;
  N.Value := AValue;
  N.Error := nil;
  FDown.OnNext(N);
end;

procedure TMaterializeObserver<T>.OnError(const AError: Exception);
var
  N: TNotification<T>;
begin
  N.Kind := nkError;
  N.Error := AError;
  FDown.OnNext(N);
  FDown.OnComplete;
end;

procedure TMaterializeObserver<T>.OnComplete;
var
  N: TNotification<T>;
begin
  N.Kind := nkComplete;
  N.Error := nil;
  FDown.OnNext(N);
  FDown.OnComplete;
end;

constructor TMaterializeObservable<T>.Create(const ASource: ISubscribable<T>);
begin
  inherited Create;
  FSource := ASource;
end;

function TMaterializeObservable<T>.Subscribe(const AObserver: IObserver<TNotification<T>>): ISubscription;
begin
  Result := FSource.Subscribe(TMaterializeObserver<T>.Create(AObserver));
end;

constructor TDematerializeObserver<T>.Create(const ADown: IObserver<T>);
begin
  inherited Create;
  FDown := ADown;
  FClosed := False;
end;

procedure TDematerializeObserver<T>.OnNext(const AValue: TNotification<T>);
begin
  { A materialized stream carries its terminal as a notification; once it is
    delivered, the trailing OnComplete must not deliver a second terminal. }
  if FClosed then
    Exit;
  case AValue.Kind of
    nkNext:
      FDown.OnNext(AValue.Value);
    nkError:
      begin
        FClosed := True;
        FDown.OnError(AValue.Error);
      end;
    nkComplete:
      begin
        FClosed := True;
        FDown.OnComplete;
      end;
  end;
end;

procedure TDematerializeObserver<T>.OnError(const AError: Exception);
begin
  if FClosed then
  begin
    AError.Free;
    Exit;
  end;
  FClosed := True;
  FDown.OnError(AError);
end;

procedure TDematerializeObserver<T>.OnComplete;
begin
  if FClosed then
    Exit;
  FClosed := True;
  FDown.OnComplete;
end;

constructor TDematerializeObservable<T>.Create(const ASource: ISubscribable<TNotification<T>>);
begin
  inherited Create;
  FSource := ASource;
end;

function TDematerializeObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TDematerializeObserver<T>.Create(AObserver));
end;

{ The Phase 8 surface }

function RepeatCount<T>(const ASource: ISubscribable<T>;
  const ACount: Integer): ISubscribable<T>;
begin
  Result := TRepeatObservable<T>.Create(ASource, ACount);
end;

function RetryWhen<T>(const ASource: ISubscribable<T>;
  const ADecider: TRetryDecider): ISubscribable<T>;
begin
  Result := TRetryWhenObservable<T>.Create(ASource, ADecider);
end;

function ThrowIfEmpty<T>(const ASource: ISubscribable<T>): ISubscribable<T>;
begin
  Result := TThrowIfEmptyObservable<T>.Create(ASource);
end;

function DefaultIfEmpty<T>(const ASource: ISubscribable<T>;
  const ADefault: T): ISubscribable<T>;
begin
  Result := TDefaultIfEmptyObservable<T>.Create(ASource, ADefault);
end;

function Every<T>(const ASource: ISubscribable<T>;
  const APredicate: TPredicate<T>): ISubscribable<Boolean>;
begin
  Result := TEveryObservable<T>.Create(ASource, APredicate);
end;

function IsEmpty<T>(const ASource: ISubscribable<T>): ISubscribable<Boolean>;
begin
  Result := TIsEmptyObservable<T>.Create(ASource);
end;

function Materialize<T>(const ASource: ISubscribable<T>): ISubscribable<TNotification<T>>;
begin
  Result := TMaterializeObservable<T>.Create(ASource);
end;

function Dematerialize<T>(const ASource: ISubscribable<TNotification<T>>): ISubscribable<T>;
begin
  Result := TDematerializeObservable<T>.Create(ASource);
end;

{ --- Phase 8 remainder: RepeatWhen, OnErrorResumeNext, Max/Min, Find/FindIndex,
    SequenceEqual, RefCount ------------------------------------------------ }

function RepeatWhen<T>(const ASource: ISubscribable<T>;
  const ADecider: TRepeatDecider): ISubscribable<T>;
begin
  Result := TRepeatWhenObservable<T>.Create(ASource, ADecider);
end;

{ TRepeatWhenObservable<T> }

constructor TRepeatWhenObservable<T>.Create(const ASource: ISubscribable<T>;
  const ADecider: TRepeatDecider);
begin
  inherited Create;
  FSource := ASource;
  FDecider := ADecider;
end;

function TRepeatWhenObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Obs: TRepeatWhenObserver<T>;
begin
  Obs := TRepeatWhenObserver<T>.Create(FSource, AObserver, FDecider);
  Result := Obs;
  Obs.Start;
end;

{ TRepeatWhenObserver<T> }

constructor TRepeatWhenObserver<T>.Create(const ASource: ISubscribable<T>;
  const ADown: IObserver<T>; const ADecider: TRepeatDecider);
begin
  inherited Create;
  FSource := ASource;
  FDown := ADown;
  FDecider := ADecider;
  FAttempt := 0;
  FClosed := False;
end;

procedure TRepeatWhenObserver<T>.Start;
begin
  FSource.Subscribe(Self);
end;

procedure TRepeatWhenObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TRepeatWhenObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TRepeatWhenObserver<T>.OnComplete;
begin
  Inc(FAttempt);
  if FDecider(FAttempt) then
    FSource.Subscribe(Self)
  else
    FDown.OnComplete;
end;

procedure TRepeatWhenObserver<T>.Unsubscribe;
begin
  FClosed := True;
end;

function TRepeatWhenObserver<T>.Closed: Boolean;
begin
  Result := FClosed;
end;

function OnErrorResumeNext<T>(const ASources: TArray<ISubscribable<T>>): ISubscribable<T>;
begin
  Result := TResumeObservable<T>.Create(ASources);
end;

{ TResumeObservable<T> }

constructor TResumeObservable<T>.Create(const ASources: TArray<ISubscribable<T>>);
begin
  inherited Create;
  FSources := ASources;
end;

function TResumeObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
var
  Coord: TResumeObserver<T>;
begin
  Coord := TResumeObserver<T>.Create(AObserver, FSources);
  Result := Coord;
  Coord.SubscribeNext;
end;

{ TResumeObserver<T> }

constructor TResumeObserver<T>.Create(const ADown: IObserver<T>;
  const ASources: TArray<ISubscribable<T>>);
begin
  inherited Create;
  FDown := ADown;
  FSources := ASources;
  FIndex := 0;
  FDone := False;
end;

procedure TResumeObserver<T>.SubscribeNext;
var
  Obs: IObserver<T>;
begin
  if FDone then
    Exit;
  if FIndex > High(FSources) then
  begin
    FDone := True;
    FDown.OnComplete;
    Exit;
  end;
  Obs := TObserver<T>.Create(
    procedure(const V: T) begin FDown.OnNext(V); end,
    procedure(const E: Exception)
    begin
      { Resume on the next source; the error is dropped (the source owns it). }
      E.Free;
      Inc(FIndex);
      SubscribeNext;
    end,
    procedure
    begin
      Inc(FIndex);
      SubscribeNext;
    end);
  FSources[FIndex].Subscribe(Obs);
end;

procedure TResumeObserver<T>.OnNext(const AValue: T);
begin
  FDown.OnNext(AValue);
end;

procedure TResumeObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TResumeObserver<T>.OnComplete;
begin
  if not FDone then
  begin
    FDone := True;
    FDown.OnComplete;
  end;
end;

procedure TResumeObserver<T>.Unsubscribe;
begin
  FDone := True;
end;

function TResumeObserver<T>.Closed: Boolean;
begin
  Result := FDone;
end;

function Max<T>(const ASource: ISubscribable<T>; const AComparer: TComparer<T>): ISubscribable<T>;
begin
  Result := TExtremeObservable<T>.Create(ASource, AComparer, emMax);
end;

function Min<T>(const ASource: ISubscribable<T>; const AComparer: TComparer<T>): ISubscribable<T>;
begin
  Result := TExtremeObservable<T>.Create(ASource, AComparer, emMin);
end;

{ TExtremeObserver<T> }

constructor TExtremeObserver<T>.Create(const ADown: IObserver<T>;
  const AComparer: TComparer<T>; const AMode: TExtremeMode);
begin
  inherited Create;
  FDown := ADown;
  FComparer := AComparer;
  FMode := AMode;
  FHas := False;
end;

procedure TExtremeObserver<T>.OnNext(const AValue: T);
begin
  if not FHas then
  begin
    FBest := AValue;
    FHas := True;
    Exit;
  end;
  if FMode = emMax then
  begin
    if FComparer(AValue, FBest) > 0 then
      FBest := AValue;
  end
  else if FComparer(AValue, FBest) < 0 then
    FBest := AValue;
end;

procedure TExtremeObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TExtremeObserver<T>.OnComplete;
begin
  { Empty emits nothing (RxJS Max/Min). }
  if FHas then
    FDown.OnNext(FBest);
  FDown.OnComplete;
end;

{ TExtremeObservable<T> }

constructor TExtremeObservable<T>.Create(const ASource: ISubscribable<T>;
  const AComparer: TComparer<T>; const AMode: TExtremeMode);
begin
  inherited Create;
  FSource := ASource;
  FComparer := AComparer;
  FMode := AMode;
end;

function TExtremeObservable<T>.Subscribe(const AObserver: IObserver<T>): ISubscription;
begin
  Result := FSource.Subscribe(TExtremeObserver<T>.Create(AObserver, FComparer, FMode));
end;

function Find<T, R>(const ASource: ISubscribable<T>; const AMapper: TMapper<T, R>;
  const AMatch: TPredicate<T>): ISubscribable<R>;
begin
  Result := TFindObservable<T, R>.Create(ASource, AMapper, AMatch);
end;

function FindIndex<T>(const ASource: ISubscribable<T>;
  const AMatch: TPredicate<T>): ISubscribable<Integer>;
begin
  Result := TFindIndexObservable<T>.Create(ASource, AMatch);
end;

{ TFindObserver<T,R> }

constructor TFindObserver<T, R>.Create(const ADown: IObserver<R>;
  const AMapper: TMapper<T, R>; const AMatch: TPredicate<T>);
begin
  inherited Create;
  FDown := ADown;
  FMapper := AMapper;
  FMatch := AMatch;
  FFound := False;
end;

procedure TFindObserver<T, R>.OnNext(const AValue: T);
begin
  if FFound then
    Exit;
  if FMatch(AValue) then
  begin
    FFound := True;
    FDown.OnNext(FMapper(AValue));
  end;
end;

procedure TFindObserver<T, R>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TFindObserver<T, R>.OnComplete;
begin
  FDown.OnComplete;
end;

{ TFindObservable<T,R> }

constructor TFindObservable<T, R>.Create(const ASource: ISubscribable<T>;
  const AMapper: TMapper<T, R>; const AMatch: TPredicate<T>);
begin
  inherited Create;
  FSource := ASource;
  FMapper := AMapper;
  FMatch := AMatch;
end;

function TFindObservable<T, R>.Subscribe(const AObserver: IObserver<R>): ISubscription;
begin
  Result := FSource.Subscribe(TFindObserver<T, R>.Create(AObserver, FMapper, FMatch));
end;

{ TFindIndexObserver<T> }

constructor TFindIndexObserver<T>.Create(const ADown: IObserver<Integer>;
  const AMatch: TPredicate<T>);
begin
  inherited Create;
  FDown := ADown;
  FMatch := AMatch;
  FIndex := 0;
  FFound := False;
end;

procedure TFindIndexObserver<T>.OnNext(const AValue: T);
begin
  if FFound then
    Exit;
  if FMatch(AValue) then
  begin
    FFound := True;
    FDown.OnNext(FIndex);
  end;
  Inc(FIndex);
end;

procedure TFindIndexObserver<T>.OnError(const AError: Exception);
begin
  FDown.OnError(AError);
end;

procedure TFindIndexObserver<T>.OnComplete;
begin
  FDown.OnComplete;
end;

{ TFindIndexObservable<T> }

constructor TFindIndexObservable<T>.Create(const ASource: ISubscribable<T>;
  const AMatch: TPredicate<T>);
begin
  inherited Create;
  FSource := ASource;
  FMatch := AMatch;
end;

function TFindIndexObservable<T>.Subscribe(const AObserver: IObserver<Integer>): ISubscription;
begin
  Result := FSource.Subscribe(TFindIndexObserver<T>.Create(AObserver, FMatch));
end;

function SequenceEqual<T>(const ALeft: ISubscribable<T>; const ARight: ISubscribable<T>;
  const AEquals: TEquality<T>): ISubscribable<Boolean>;
begin
  Result := TSequenceEqualObservable<T>.Create(ALeft, ARight, AEquals);
end;

{ TSequenceEqualCoordinator<T> }

constructor TSequenceEqualCoordinator<T>.Create(const ADown: IObserver<Boolean>;
  const AEquals: TEquality<T>);
begin
  inherited Create;
  FDown := ADown;
  FEquals := AEquals;
  FLeft := nil;
  FRight := nil;
  FLeftDone := False;
  FRightDone := False;
  FClosed := False;
end;

procedure TSequenceEqualCoordinator<T>.TryEmit;
var
  I: Integer;
  Equal: Boolean;
begin
  { Compare only once both sides are done, so the whole arrays are present. }
  if (not FLeftDone) or (not FRightDone) or FClosed then
    Exit;
  FClosed := True;
  Equal := Length(FLeft) = Length(FRight);
  if Equal then
    for I := 0 to High(FLeft) do
      if not FEquals(FLeft[I], FRight[I]) then
      begin
        Equal := False;
        Break;
      end;
  FDown.OnNext(Equal);
  FDown.OnComplete;
end;

procedure TSequenceEqualCoordinator<T>.PushLeft(const AValue: T);
begin
  if FClosed then
    Exit;
  SetLength(FLeft, Length(FLeft) + 1);
  FLeft[High(FLeft)] := AValue;
end;

procedure TSequenceEqualCoordinator<T>.PushRight(const AValue: T);
begin
  if FClosed then
    Exit;
  SetLength(FRight, Length(FRight) + 1);
  FRight[High(FRight)] := AValue;
end;

procedure TSequenceEqualCoordinator<T>.LeftDone;
begin
  FLeftDone := True;
  TryEmit;
end;

procedure TSequenceEqualCoordinator<T>.RightDone;
begin
  FRightDone := True;
  TryEmit;
end;

procedure TSequenceEqualCoordinator<T>.Unsubscribe;
begin
  FClosed := True;
end;

function TSequenceEqualCoordinator<T>.Closed: Boolean;
begin
  Result := FClosed;
end;

{ TSeqEqualLeftObserver<T> }

constructor TSeqEqualLeftObserver<T>.Create(const ACoord: TSequenceEqualCoordinator<T>);
begin
  inherited Create;
  FCoord := ACoord;
end;

procedure TSeqEqualLeftObserver<T>.OnNext(const AValue: T);
begin
  FCoord.PushLeft(AValue);
end;

procedure TSeqEqualLeftObserver<T>.OnError(const AError: Exception);
begin
  FCoord.FDown.OnError(AError);
end;

procedure TSeqEqualLeftObserver<T>.OnComplete;
begin
  FCoord.LeftDone;
end;

{ TSeqEqualRightObserver<T> }

constructor TSeqEqualRightObserver<T>.Create(const ACoord: TSequenceEqualCoordinator<T>);
begin
  inherited Create;
  FCoord := ACoord;
end;

procedure TSeqEqualRightObserver<T>.OnNext(const AValue: T);
begin
  FCoord.PushRight(AValue);
end;

procedure TSeqEqualRightObserver<T>.OnError(const AError: Exception);
begin
  FCoord.FDown.OnError(AError);
end;

procedure TSeqEqualRightObserver<T>.OnComplete;
begin
  FCoord.RightDone;
end;

{ TSequenceEqualObservable<T> }

constructor TSequenceEqualObservable<T>.Create(const ALeft: ISubscribable<T>;
  const ARight: ISubscribable<T>; const AEquals: TEquality<T>);
begin
  inherited Create;
  FLeft := ALeft;
  FRight := ARight;
  FEquals := AEquals;
end;

function TSequenceEqualObservable<T>.Subscribe(
  const AObserver: IObserver<Boolean>): ISubscription;
var
  C: TSequenceEqualCoordinator<T>;
begin
  C := TSequenceEqualCoordinator<T>.Create(AObserver, FEquals);
  Result := C;
  FLeft.Subscribe(TSeqEqualLeftObserver<T>.Create(C));
  FRight.Subscribe(TSeqEqualRightObserver<T>.Create(C));
end;

function RefCount<T>(const AConnectable: IConnectableObservable<T>): ISubscribable<T>;
begin
  { RefCount is Share's body over an existing connectable: no source needed. }
  Result := TSharedObservable<T>.Create(nil, AConnectable);
end;

end.
