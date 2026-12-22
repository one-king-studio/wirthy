unit Wirthy.CacheDiskSeam;
{ THE SEAM between a cache protocol and the disk tier.

  WHY IT IS ITS OWN UNIT AND NOT PART OF THE PROTOCOL. A protocol parses and
  serialises; it does not open databases. If the protocol's unit imported the
  disk tier, every build of the protocol would link SQLite - including the
  isolation gate (examples/cache_standalone.pas), which is compiled with the
  cache closure and must stay linkable without the amalgamation. So the
  protocol depends on THIS: an enum, a few status codes and one interface. The
  host (Wirthy.CacheHost) owns the tier and does the work.

  WHY THE HOST TAKES THE OPERANDS, NOT A JOB. The protocol has the decoded
  argv (slices into its arena) and nothing else; building the offloadable job is
  the host's business, because the job needs the database and the pool.

  THE ANSWER CROSSES AS A STATUS CODE, because IProtocolHost.TakeParked hands
  back a Word and a string and nothing else. So the codes carry the ANSWER, not
  just success: see the CacheJob* constants. }

{$mode delphi}{$H+}

interface

const
  { The operation. One entry per command the disk tier can answer ATOMICALLY in
    a single statement. }
  { 200: the operation completed; the body is its result. }
  CacheJobOk = 200;
  { 404: GET of a key that is absent or expired. NOT an error - the reply is a
    nil bulk string, exactly as the memory store answers a miss. }
  CacheJobMiss = 404;
  { 414: the key is over the cap. Nothing was stored. }
  CacheJobKeyTooLarge = 414;
  { 409: INCR/DECR on a value that is not a base-10 Int64. The row is untouched;
    the protocol answers the command's own error, not a generic one. }
  CacheJobNotANumber = 409;
  { 422: the increment would overflow. Again, the row is untouched. }
  CacheJobOverflow = 422;
  { 500: the engine raised; the body is the engine's own message. }
  CacheJobError = 500;

type
  { WHICH TIER A PROTOCOL READS AND WRITES. Memory is the default. Disk parks
    every store operation on the work pool - the reactor never calls SQLite.
    HYBRID IS RAM AS A HOT TIER OVER SQLITE: SQLite is the source of truth, a
    GET checks RAM first and promotes a disk hit, a SET writes both, and an LRU
    eviction drops a key from RAM without losing it - SPEC § Storage modes. }
  TCacheStorageMode = (csmMemory, csmDisk, csmHybrid);

  TCacheDiskOp = (
    cdGet,             { -> CacheJobOk + value bytes, or CacheJobMiss }
    cdSet,             { -> CacheJobOk }
    cdDel,             { -> CacheJobOk, body '1' when a row went }
    cdExists,          { -> CacheJobOk, body '1' when the key is live }
    cdTtl,             { -> CacheJobOk, body the TTL in ms (-2 / -1 as usual) }
    cdCount,           { -> CacheJobOk, body the LIVE key count (DBSIZE) }
    cdFlush,           { -> CacheJobOk, body '1' when anything went (FLUSHALL) }
    cdExpire,          { -> CacheJobOk, body '1' when the deadline was set (or
                         the key deleted for a past deadline) (EXPIRE/PEXPIRE) }
    cdPersist,         { -> CacheJobOk, body '1' when a TTL was really cleared
                         (PERSIST) }
    cdIncr,            { the delta is AValue as text; -> CacheJobOk + the new
                         value, or CacheJobNotANumber / CacheJobOverflow }
    cdGetForPromote);  { HYBRID ONLY: a GET that also reports the deadline, so
                         the key can be promoted into the RAM tier with its
                         EXACT TTL. The body is 8 bytes of Int64 deadline
                         followed by the value bytes - see the job. A guessed
                         deadline would either make a key immortal or expire
                         it early, which is why this op exists at all. }

  { What a disk-mode protocol asks the loop for: run this operation off the
    reactor thread on the connection's behalf. False when it cannot take it
    (no host, no disk, no pool, queue full) - the protocol then answers its own
    refusal rather than parking on something nobody will resume.

    ATtlMs is a RELATIVE lifetime in milliseconds (0 = no expiry), not an
    absolute deadline. The host owns the disk store and therefore its clock, so
    the host turns it into the absolute deadline the record needs. Passing an
    absolute deadline from here would assume the protocol's clock and the
    disk's are the same - true in production and false in every test that
    injects one. }
  ICacheDiskHost = interface
    ['{2E9A4C77-1B58-4F0D-9E6A-7C3D5B8A1F42}']
    function ParkOnDiskOp(ASlot: Integer; AOp: TCacheDiskOp;
      const AKey, AValue: AnsiString; ATtlMs: Int64): Boolean;
  end;

implementation

end.
