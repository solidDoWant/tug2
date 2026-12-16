# LoadoutSaver (all slots)

`LoadoutSaverSlots.sp` — a sibling of `LoadoutSaver.sp` that saves **every** item a player is
carrying, not just the three the stock buy menu happens to expose.

The two plugins register the same commands and **must never be loaded together**. Both servers run
this one; the original's build stage is kept in the `Dockerfile` for rolling back. Each image copies
one stage or the other, never both.

Player-facing behaviour is unchanged — `!savelo`, `!loadlo`, `!clearlo`, `!listlo`, `!dello`, named
loadouts, the cap, the cooldowns and the supply check all work exactly as documented in
[LoadoutSaver.md](LoadoutSaver.md). The one addition is `!loadcode`, below.

## What was actually wrong

Three separate things, all of which silently dropped items on **save**, so they could never be
restored no matter what the load path did.

### 1. Only three weapons were ever read

```sourcepawn
ExtractWeaponData(GetPlayerWeaponSlot(client, 0), primaryBuffer, ...);
ExtractWeaponData(GetPlayerWeaponSlot(client, 1), secondaryBuffer, ...);
ExtractWeaponData(GetPlayerWeaponSlot(client, 3), explosiveBuffer, ...);
```

`GetPlayerWeaponSlot` wraps `CBaseCombatCharacter::Weapon_GetSlot`, which returns the **first**
weapon in a bucket and stops. There is no way to ask it for the second. So any slot other than 0, 1
and 3 was never read, and neither was a second item sharing a bucket with those three.

This version walks `m_hMyWeapons` instead and asks each weapon for its own slot through
`CBaseCombatWeapon::GetSlot` — a plain virtual whose offset is already in
`gamedata/insurgency.games.txt`, so no new signature and no reverse engineering.

### 2. Two array bounds were short of what the game networks

Confirmed by dumping the server's send table (`sm_dump_netprops`), not by inference:

| Array | Entries networked | Entries the original read | Result |
| --- | --- | --- | --- |
| `m_EquippedGear` | **7** | 6 (`MAX_GEAR_SLOTS`) | the last gear slot is dropped |
| `m_upgradeSlots` | **10** | 8 (`MAX_WEAPON_UPGRADES`) | the last two upgrades on every weapon are dropped |

The gear one is not hypothetical here: the night-vision `misc1` slot this repo adds to the theater
is exactly the kind of item that lands past the old bound.

Both counts now come from `GetEntPropArraySize` at runtime, so a future theater change cannot
reintroduce the problem. The `#define`s that remain are upper bounds for buffer sizing only.

### 3. The schema had nowhere to put a fourth item

`loadouts` has one column per category — `gear`, `primary_weapon`, `secondary_weapon`, `explosive`.
Even a perfect read had nowhere to store anything else.

## Storage

Items are stored **by name**, and the schema is normalised.

```
theater_items    id, category, name                      every item name ever seen
loadouts_slots   id, steam_id, class_template, name       the set
loadout_items    loadout_id, ordinal, item_id,            one row per item
                 slot, parent_ordinal
```

### Why names rather than ids

Theater ids are assigned at parse time and shift whenever the theater is edited — add one weapon and
every id after it moves. A stored id therefore does not survive a theater change: it keeps
resolving, just to a *different item*, so a loadout silently becomes wrong with nothing to detect.
Names are stable, and [`gg2_theater_items`](gg2_theater_items.md) turns them back into ids for
whatever theater is loaded.

That also improves the failure mode. An item the theater no longer defines resolves to nothing, so
it is skipped with a log line and the player is told how many items did not arrive — and if the item
ever comes back, the loadout works again.

### Why normalised

**Not to save space.** Twenty items at ~25 bytes a name is ~500 bytes inline, and a row per item
costs about that much again in Postgres row headers, while multiplying row count by ~20. The reasons
are integrity and queryability: foreign keys instead of a text blob nothing can validate, deletes
that cascade instead of leaving orphans, and "which loadouts use this weapon" as a real query rather
than a `LIKE` over a separator-delimited string.

`theater_items.id` is a surrogate and is **deliberately not** the theater's id for the same item.
The theater's id is the unstable thing this schema exists to avoid storing.

### The two columns that carry the old format's meaning

`slot:def,upg,upg;...` encoded two things by position that now need to be explicit:

- **`ordinal`** is buy order, and it is load-bearing. The apply path buys weapons in this order and
  reads each weapon's purchase index back afterwards, so two grenades sharing a slot must go back in
  the order they were saved. Every read is `ORDER BY ordinal`.
- **`parent_ordinal`** is the nesting. An upgrade row points at the ordinal of the weapon it is
  installed on; `NULL` for weapons and gear.

Sub-slot is deliberately not stored — the buy passes `-1` for it, meaning "next free", so position
within a slot follows from `ordinal` alone.

### Saving is a transaction

Four statements, in order: add any unseen names, upsert the set, drop its existing items, insert the
new ones joining names back to ids. The set is addressed by its natural key in the last statement
rather than by an id carried between them, which keeps each statement independent and avoids needing
`RETURNING` across a transaction.

The named-loadout cap stays inside the set upsert, so two saves racing each other cannot both see
room, with the database trigger as the hard backstop.

## Importing LoadoutSaver's loadouts

A server switching over brings its existing `loadouts` rows across once, by listing
`loadout_saver_slots_import_legacy.sql` after `loadout_saver_slots.sql` in its
`database-migrations.cfg`. Main does; test does not, because its old rows were saved against
earlier versions of its theater.

The old rows hold theater **ids**, and only the running server knows what they are called, so the
work is split:

1. The migration files an import request in `loadouts_slots_imports` and defines
   `import_legacy_loadouts()`.
2. When the theater has been read and the database is connected, the plugin asks whether an import
   is pending. If one is, it stages the loaded theater's id → name table in
   `loadouts_import_theater_ids` and calls the function, in **one transaction**. A failure changes
   nothing and is retried on the next map.
3. The function converts every row: gear first, then primary, secondary and explosive, each weapon
   followed by its upgrades. Ordinals are numbered as items are written, so they stay contiguous even
   when an unknown id is dropped. A dropped weapon takes its upgrades with it.
4. A set that would conflict with one saved since the switch is skipped, so the newer one wins. So
   is a named set for a player already at the cap. The counts are recorded in
   `loadouts_slots_imports`. `loadouts` itself is only read.

Verified against a copy of main's data (5,064 sets from 2,095 players, 2026-10-26) on PostgreSQL 18,
staged with ids decoded from the live server's `listtheateritems`:

- Every set was imported and no item was dropped. The only unresolved tokens were 36 `-1` gear
  placeholders, which are empty slots.
- Re-encoding the result into the old column format reproduced every source row exactly.
- 64,221 of the 64,228 saved weapon+upgrade pairs fit their weapon's `allowed_weapons`. The other 7
  look like loadouts saved under an older theater, and they come across unchanged.

## Melee is excluded, and the game is why

`sm_loadout_skip_slots` defaults to `"2"`. `CPlayerInventory::RefundAll` — all that
`inventory_sell_all` does — walks the purchase list and skips any entry whose slot is 2:

```
cmp DWORD PTR [eax+edi*1+0x30],0x2    ; purchase[i].m_iSlot == 2 ?
je  skip                              ; the knife is never sold
```

So melee survives `inventory_sell_all` and is still in the inventory when a loadout is applied.
Re-buying it would either burn supply on a second knife in the next free sub-slot, or be refused
outright. Neither is what the player asked for, so it is left out of saved loadouts entirely and the
class template keeps providing it.

This is also the missing piece of why the original plugin's positional upgrade index worked at all:
the surviving melee entry occupies purchase index 0, so the first weapon it bought landed at index
1 — exactly the number it was passing.

Other slots are deliberately not excluded. A medic's healthkit is refunded by `inventory_sell_all`
like anything else, so re-buying it is symmetric and costs what it originally cost.

## Loading while dead

`!loadlo` (bare or named) typed while dead is fetched and checked straight away — an unknown or
ambiguous name, or a cross-class load that is disabled, is reported then — but nothing is bought.
The request is held and applied once the player is alive again, at least 1 second after their
`player_spawn` (a respawn or a medic's revive), wherever they are, through the same `ApplyLoadout`
path as a live load (see below for how the kit is handed over away from a resupply point). Typing it again while dead replaces the held one; a bare
`!loadlo` resolves to the class the player actually spawns as. While a load is held, the class-pick
auto-load stands aside so it cannot overwrite it.

No new purchase path is involved, so nothing can be bought that a live load could not buy: every
item still goes through `inventory_buy_*`, which applies class restrictions and supply cost, and the
usual "N item(s) could not be equipped" read-back runs after it. The automatic class-pick and
`inventory_reset` loads are not held — they were dropped while dead before and still are.

### Only where the player can resupply (issue #145)

The `inventory_buy_*` commands only edit the purchase list. The kit is handed over by the
`inventory_resupply` the load ends with, i.e. `CINSPlayer::Resupply(false)`, which gives nothing
unless `CINSPlayer::CanOpenInventoryMenu()` holds: `m_iPlayerFlags` 0x80 (resupply allowed) or
0x800 (in a spawn zone) (read off `server_srv.so`; both bits verified live in issue #113). A held load
that fired as the player respawned outside one — a counterattack respawn — bought into the list and
left them with the kit they spawned with.

So:

- **A load typed while dead** ends with `CINSPlayer::Resupply(true)` (SDKCall, `tug2.games`) instead
  of `inventory_resupply`. The force skips `CanOpenInventoryMenu()` and the resupply delay
  (`CanResupplyNow()`), so the kit is handed over wherever the player respawned or was revived.
  Everything else it does is a normal resupply's: it counts toward the coop resupply-delay penalty,
  and it tops health up to full only when the player spawned more than 60 s ago (`CINSPlayer+0x1bd0`,
  set in `CINSPlayer::Spawn()`, compared with 60.0), which a load a second after a respawn or revive
  never is, so a revived player keeps the health the revive gave them. Without the gamedata entry it
  falls back to the next point.
- **A manual `!loadlo` or `!loadcode` typed while alive** away from a resupply point is held until
  the player reaches one (a 0.5 s poll), with a message, instead of buying into a list the game won't
  hand over.
- The automatic loads (class pick, `inventory_reset`) are unchanged: they come in the spawn zone or
  from the open buy menu.

## Loadout codes (`!loadcode`)

The Discord bot suggests loadouts as text and attaches a short code. `!loadcode <code>` (console
`sm_loadcode <code>`) buys that loadout for the player's **current** class. The bot never applies
anything; the player chooses to. Nothing is saved.

A code is decoded into the same in-memory item list a saved loadout is read into and handed to
`ApplyLoadout`, so there is no second purchase path: the same `inventory_sell_all` /
`inventory_buy_*` sequence, gear before weapons, upgrades bought onto their weapon's purchase index,
the same load cooldown, the same hold-until-respawn when typed while dead (the code is re-decoded on
spawn), and the same "N item(s) could not be equipped" read-back for anything the class refuses or
the player cannot afford. The two differences are both about there being no saved set behind it: the
read-back does not say "your saved loadout is unchanged", and a short code load clears the save
guard instead of arming it.

No class needs to be known first and no Steam id is needed, since there is no set to pick and no
database involved.

### Format, version 1

Fixed - the bot encodes to exactly this.

- Text is base64url (RFC 4648 §5, `A-Z a-z 0-9 - _`), **no padding**. Surrounding whitespace (and
  console quotes) is ignored; any other character is rejected.
- Decoded bytes:
  - byte 0: version, `1`.
  - then 2-byte records `[tag][engine id]`. Tag `1` gear, `2` weapon, `3` upgrade, which goes on
    the most recent weapon record before it. The id (1..255) is the item's id in that category in
    the **loaded** theater - the id `TheaterItem_Name` / `TheaterItem_Find` from
    [`gg2_theater_items`](gg2_theater_items.md) use, which is the engine's own.
  - last 2 bytes: big-endian CRC-16/CCITT-FALSE (poly `0x1021`, init `0xFFFF`, no reflection, xorout
    0) over each record's theater name, lower-cased, joined with `\n`, no trailing newline, in record
    order. Check value: `"123456789"` → `0x29B1`, asserted when the plugin starts.
- Records are bought in order, so a stack of grenades is the same weapon record repeated.

Storing theater ids is exactly what the [storage section](#why-names-rather-than-ids) warns against,
and it is acceptable here only because of the checksum. A code is short-lived, and the checksum is
over **names**: after a theater edit an id either names nothing or names a different item, and either
way the recomputed checksum differs, so a stale code is refused whole rather than buying the wrong
kit.

### Worked example

Gear 5 `sec_heavy_armor`, weapon 12 `weapon_m4a1`, upgrade 40 `optic_aimpoint` on it:

```
checksum over  "sec_heavy_armor\nweapon_m4a1\noptic_aimpoint"  = 0x6759
bytes          01  01 05  02 0C  03 28  67 59
code           AQEFAgwDKGdZ
```

so `!loadcode AQEFAgwDKGdZ` - on a theater where those three ids have those three names.

### What a code cannot do

| Input | Behaviour |
| --- | --- |
| Empty | Usage message |
| Not base64url, wrong version, odd length, no records, unknown tag, id 0, upgrade before any weapon | "That isn't a valid loadout code (reason)" plus usage; nothing bought |
| Any id the loaded theater does not define, or the checksum does not match | "That code was made for a different theater version. Ask the bot for a fresh one." Nothing bought, logged with the code |
| Theater not read yet | Same "Loading is unavailable right now" as `!loadlo` |
| Items the class cannot have or the player cannot afford | Skipped by the game, reported by the read-back, as for `!loadlo` |

Two things for the encoder to know:

- **Leave melee out.** Saved loadouts never contain slot 2 (see above) because the knife survives
  `inventory_sell_all`. The plugin cannot tell a weapon's slot from its theater id alone, so a code
  that includes the knife makes it buy a second one or have it refused.
- **Mind chat length.** A Source chat line is cut at about 127 characters, and `!loadcode ` takes 10,
  so a code typed in chat should stay under roughly 115 characters (about 40 records). The console
  takes up to 512.

## Failure modes

| Situation | Behaviour |
| --- | --- |
| `GetSlot` offset missing from gamedata | Saving refused with a chat message; loading still works. A save with no slot information would record every weapon as slot 0, which is worse than no loadout at all |
| A stored item does not parse | That item is skipped and logged; the rest of the loadout still applies |
| Database unavailable | Same as the original — failure message, reconnect on a timer |
| Named loadout's armor or vest is the other class's variant (`sec_heavy_armor` saved as a rifleman, loaded as a medic, or the reverse) | The class refuses it (`class_restricted`), so the `sec_medic_` counterpart — or the plain `sec_` one — is bought instead. Gear that still doesn't go on counts toward "N item(s) could not be equipped" like a weapon would |

## Testing

- `spcomp` and a throwaway Postgres cover the schema, the import and every query the plugin issues.
  All of that has been run: old rows convert exactly, the named cap still fires at 15, and a rerun of
  the migration is a no-op.
- Everything past that needs a live server with the theater loaded. In particular: whether a weapon
  in a theater-added slot round-trips, and whether upgrades on a fourth or later item land on the
  right gun.
- Quick check once deployed: save a loadout on a class that carries more than three items, then
  `SELECT weapons FROM loadouts_slots WHERE steam_id = <id>` and look for slots other than 0, 1 and
  3. The maintenance queries at the bottom of `loadout_saver_slots.sql` have this ready to paste.
