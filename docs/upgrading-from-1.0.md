# Upgrading from LOOK 1.0.x

This page lists every change that can make a program written for LOOK 1.0.x behave
differently, what you see when it does, and what to write instead. This page is updated in the
same commit as each change, so it is complete for the code it ships with.

Each entry says how the change shows up:

- **Error at load** — the program does not start; the message names the line.
- **Error at run time** — the statement throws; the message names the cause.
- **Silent** — the program runs and gives a different result. These are the ones to read
  carefully.

What still works but warns, and will stop working in a later release, is collected in
[Deprecations](deprecations.md): what goes away, what to write instead, and what `lk fix` does.

## Structs

### One way to write a field — error at load

A field is `name type`, optionally followed by `= default`.

```
struct User {
    name  string
    age   int = 18
    score ?float        # may be null
    tags  array
    boss  User          # another struct; may be null
    note  any           # takes every value
}
```

The two 1.0.x spellings, a bare `name` and `name: default`, are parse errors. The message
says what to write.

Types: `int`, `float`, `string`, `bool`, `array`, `map`, `fn`, `any`, or the name of a
struct. A leading `?` allows null. An unknown type name stops a web application at
startup, before the first request.

### A field without a default starts at its zero value — silent

In 1.0.x a field without a default was null. Now `int` starts at `0`, `float` at `0.0`,
`string` at `""`, `bool` at `false`, `array` and `map` empty (a fresh one per instance).
`?type`, `any`, `fn` and struct-typed fields start at null.

Code that tested `$u.name == null` to mean "not set" must declare the field `?string`.

### Values are checked against the field type — error at run time

Both at construction and on every later assignment. An `int` may be written to a `float`
field and is converted. Null is accepted only by `?type`, `any`, `fn` and struct-typed
fields.

### The shape is fixed — error at run time

Reading or writing a field that the struct does not declare is an error. 1.0.x returned
null on read and silently added the field on write.

### A struct is declared once, at the top level — error at load

A struct declaration must stand at the top level of a file. Inside a function, a closure
or a block it is a parse error.

Declaring the same name a second time with different fields, types or defaults is an
error: a parse error naming the first line when both are in one file, an error when the
second file is loaded otherwise. Reading the identical declaration again is fine.

### A struct is not an array — error at run time

In 1.0.x a struct was a map internally, so `count()` and `array::` functions worked on
it, and `array::set` could bypass the declaration. A struct is now its own kind of value.

- `$s.field` reads and writes a field. `$s["field"]` does the same and is the way to use a
  field name held in a variable; an unknown name is an error either way.
- `$s[0]`, `count($s)` and every `array::` function given a struct are errors.
- A struct may be an element of a list or a value in a map like any other value.
- `foreach`, `json::encode` and templates still see the fields, in declaration order.

## Arrays, maps and structs are values

### Assigning or passing gives the receiver its own value — silent

```
$a = [1, 2, 3]
$b = $a
$b[0] = 9          # $a is still [1, 2, 3]
```

In 1.0.x `$a` and `$b` were the same array. The same holds for function arguments and
return values, for maps and for structs, at every depth.

The pattern that breaks is a function that changes its parameter and does not return it:

```
function add_total($order) { $order["total"] = 42 }
add_total($o)      # 1.0.x: $o has "total".  Now: $o is unchanged.
```

Return the value and assign it:

```
function add_total($order) { $order["total"] = 42
    return $order }
$o = add_total($o)
```

No copy is made on assignment; a value is copied only when it is written to while still
shared, so passing a large array to a function that only reads it costs nothing.

This is the one change that would otherwise pass silently, so it is reported. A function
that changes a parameter (`$p[i] = …`, `$p.field = …`, `push($p, …)`, `pop($p)`) and then
neither returns it nor passes it on gets one line when the file is loaded — on the command
line, at web startup, and for files loaded with `use`:

```
[WARN ] [check] app.lk:12: function add_tag() changes its parameter $post (push() changes it)
but never returns it or passes it on; arrays and structs are values, so the caller's $post
does not change — return the new value
```

The program still runs. `lk --check` reports the same finding as an error (a `CHECK` line,
exit status 1), so it can stop a build. Run `lk --check` on every file of an application
before upgrading and return the changed value from each function it names.

The check is deliberately narrow and prefers missing a case to a false alarm: a parameter
the function assigns as a whole (`$p = …`) is its own variable and is not checked, nor is
a variadic parameter.

### A list is never a map, and a map prints as `["k" => v]` — security fix, silent

In 1.0.x a map was a list whose first element was the text `"__assoc__"`, so any list starting
with that text was taken for a map: a JSON body `["__assoc__", "role", "admin"]` reached the
application as a map with `role => admin`, and form or query arrays could do the same. Now a
list stays a list whatever it contains — from JSON, a form, a query string or a literal — and
`json::encode` writes it back as an array.

Converting a map to text shows its keys and values: `"" . ["k" => 3, "ad" => "x"]` is
`["k" => 3, "ad" => "x"]` (it was `[__assoc__, k, 3, ad, x]`). Text inside a list, map or
struct is written in quotes, so a number and a text never look the same: `"" . [1, "a", "1"]`
is `[1, "a", "1"]` (it was `[1, a, 1]`); a text on its own prints without quotes, as before.
Use `json::encode` when the text is meant for another program.

### The value of `error::new()` is an `Error` struct — was silent

In a `catch`, the value thrown by `error::new($type, $message, $code)` is the built-in struct
`Error{type, message, code}`: read it with `$e.type` or `$e["type"]`, and `json::encode($e)` writes
`{"type": …, "message": …, "code": …}`. In 1.0.x it was a plain list, so `$e["type"]` was always
`null` and `error::is` read any list in pairs — `error::is(["type", "admin"], "admin")` was
`true`. Now `error::is`, `error::message` and `error::code` read only an `Error` made by
`error::new()`: no list, map or value decoded from JSON passes for one. A program cannot declare
its own `struct Error`. An uncaught one is reported as `type: message`. `error::new(...)` on a
line of its own still throws; `throw` in front of it stays optional.

### `push` and `pop` change the variable you name — silent

`push($list, $x)` and `pop($list)` still modify `$list` in place, including paths such as
`push($order["lines"], $x)` (both are deprecated now; see below and `lk fix`). Two differences:

- they change only that variable, not other variables that held the same array;
- `push` returns the new length. In 1.0.x it returned the array.

### `push` onto a map is an error — was silent data loss

`push($m, $x)` and `array::push($m, $x)` on a map now stop with
`push() cannot add to a map; use $m[$key] = $value` (the error names `array::push()` when that
was the call), with its line. In 1.0.x the value was added without a key: the keys and values
after it no longer lined up, keys added later read as `null`, and printing the map showed its
internal marker. Add to a map with `$m[$key] = $value`. `push` onto a list is unchanged.

### List functions on a map are an error; `contains` looks at values only — security fix

In 1.0.x the `array::` functions saw a map's internal layout, not its entries:
`array::contains(["admin" => 0], "admin")` was `true` (it searched the keys too, so a check
like `array::contains($body["roles"], "admin")` passed when a client sent
`{"roles": {"admin": 0}}` instead of a list); `reverse` and `join` printed the internal
marker; `slice`, `chunk` and `zip` cut it in the wrong places; `pop` took the last value and
left its key, so the next value added was lost.

- `pop`, `array::pop`, `array::sort`, `slice`, `chunk`, `zip`, `reverse`, `unique`, `flatten`,
  `join` / `string::join`, `max` / `min` / `math::max` / `math::min` on a map stop with
  `<function> takes a list, not a map; use array::values($m) first`.
- `array::contains`, `find`, `any`, `all` and `reduce` look at the map's values.
- `array::map` and `array::filter` give the callback each value and keep the keys:
  `array::map(["a" => 1], fn($v) => $v * 10)` is `["a" => 10]`.

Lists behave as before. To check input that may be either, use `type::is_map($x)` (new): it is
`true` for a map and a JSON object, `false` for a list, `[]` and a JSON array. `type::of` still
says `"array"` for both. When only the values matter, call `array::values($x)` first.

### `max` and `min` work as documented — was silent

`max($list)` / `min($list)` returned the list itself (`max([3, 9, 2])` was `[3, 9, 2]`), and with
more than two arguments only the first two were compared (`max(1, 2, 8)` was `2`). They now give
the largest / smallest element or argument, like `math::max` / `math::min`; an empty list gives
`null`.

### A closure captures the value — silent; writing to it is an error at load

A closure takes the value of what it captures at the moment it is created, and cannot
change it. This holds for the names in `use (...)`, for the names an anonymous or arrow
function uses from the function around it, and for a named function declared inside
another function.

```
function report() {
    $n = 1
    $f = fn() => $n
    $n = 2
    return $f()        # Now: 1.  1.0.x: 2.
}
```

Two things follow.

**A later change outside is not seen (silent).** In 1.0.x the closure saw the variable as
it was when called. `lk --check file.lk` lists every such place as `WARN ... [capture-stale]`
with the line of the later change. A closure created in a loop keeps the value of its own
iteration.

**A closure cannot change what it captured (error at load).** Assigning to it, assigning to
an element or a field, `+=` and the like, `++`, `push()` and `pop()` on a captured variable
are parse errors; the program does not start. Return the new value and assign it outside:

```
# 1.0.x
$add = function($x) use ($list) { push($list, $x) }
$add(1)

# Now
$add = fn($list, $x) => array::push($list, $x)
$list = $add($list, 1)
```

A variable a closure assigns before it reads it is the closure's own local, as before, even
when the function around it has a variable of the same name.

Top-level variables are not captured unless they are named in `use (...)`: a function or a
closure that reads `$config` without `use` reads the global as it is when called.

A closure cannot call itself through the variable it is being assigned to
(`$fib = function($n) use ($fib) {...}`): at that moment `$fib` has no value yet. Write a
named function when you need recursion.

A closure handed to another thread (`parallel`, timers, WebSocket and SSE handlers) still
gets its own copy of everything it captured.

### Reading with `[...]` follows one rule

```
$row["missing"]                     # null — a key the map does not have
$user = null
$user["name"]                       # null — null reads as an empty map
$row["address"]["city"] ?? ""       # "" when there is no address: the chain is null, `??` does the rest
"abc"[1]                            # error — a string is not an array
$count["x"]                         # error when $count is a number
```

- A key that an array or a map does not have reads as `null`.
- Reading from `null` gives `null`. `null` reads as an empty map, the way reading a nil map
  is not an error in Go; a chain through a missing step is simply `null`, and `??` needs no
  special meaning to give it a default.
- Reading from a string, a number or a boolean is an error. That is not a missing value but
  a wrong type:

  ```
  Index operator requires an array: cannot read ["x"] of an integer — only arrays, maps and
  structs can be indexed (a missing key and null both read as null)
  ```

The same holds for `$x.field`.

What changes from 1.0.x depends on the engine the code ran on. On the VM (the default)
all of these read as `null`, the wrong types included: `"abc"["k"]` and `$number["k"]` are
errors now. On the tree-walk engine all of them were errors, `null` included: reading from
`null` gives `null` now. Running LookPress and every published module, package and example
on this version did not hit the error once.

### `==` compares content — silent

`==` and `!=` on two arrays, maps or structs compare what they hold, at every depth.
In 1.0.x the result was always false for arrays and maps.

- lists: same length and equal elements in the same order;
- maps: the same keys with equal values; the order the keys were added in does not matter;
- structs: the same struct name and equal fields;
- an empty list and an empty map are equal.

Elements compare by the usual rule: `[1] == [1.0]` is true, `[1] == ["1"]` is false.
Functions, channels and connections still compare by identity.

### A number that does not fit is an error — was silent

- A literal `0x` or `0b` with no digits after it was `0`. It is now an error at load:
  `hexadecimal literal 0x has no digits`.
- A string holding a whole number outside the 64-bit range became `0` wherever it was used as a
  number: `$list["99999999999999999999"]` read the first element, `6 & "99999999999999999999"`
  gave `0`. It is now an error that says the value does not fit in 64 bits (`int()` and
  `type::to_int()` already worked this way). Keep a large ID as a string; as a map key it works
  as before.

A string that is not a number at all keeps the lenient rule: `int("abc")` is `0`.

### `len` and `count` count the characters of a text — was its bytes

`len($s)`, documented as the short form of `string::len`, counted bytes: `len("éé")` was `4`.
It now counts characters, as `string::len` does (`2`); so does `count($s)`. Lists and maps are
unchanged. Where you need the number of bytes (a `Content-Length`, binary data, a protocol
field), use `strlen($s)`: `strlen("éé")` is `4`.

### `array::slice` with a negative length leaves elements out at the end — was an empty list

`array::slice([1, 2, 3], 0, -1)` returned `[]`: a negative length was taken as 0. It now leaves
that many elements out at the end, as PHP's `array_slice` does: `[1, 2]`.

### `array::set` on a list: a whole-number key is an index — was a duplicate key

`array::set($list, "1", $v)` turned the list into a map and kept both `"1"` entries:
`array::set([1, 2, 3], "1", "X")` was `{"0":1,"1":2,"2":3,"1":"X"}` with a `count` of 4. A key
that is a whole number, written as a number or as text (`"1"`, `"01"`, `"+1"`), is now an index,
and a negative one counts from the end, as in `$list[k] = $v`: the result is `[1, "X", 3]`.

### A failed nested write changes nothing — was a half-made level

`$m["q"][3] = 1` where `$m` has no `"q"` fails (a new list starts at index 0), but it used to
create `"q"` first: after a `try`/`catch`, `$m` held an empty `"q"`. The write now checks the
whole path before it creates a level, so a failed write leaves the variable as it was.

### `push($list, $x)` is deprecated — write `$list = array::push($list, $x)`

There were two ways to add to a list. `push($list, $x)` changed the variable it was given, the one
exception to the rule that values are values; `$list = array::push($list, $x)` returns the new list,
as Go's `a = append(a, x)` does, and is compiled to an in-place append (no copy). The second is the
way to write it. In this release `push()` still works, and each file that uses it gets one warning
— at load in the log, and from `lk --check` as `WARN … [push-deprecated]` — naming the first call
and how many there are. A later release will make `push()` an error. A path works the same way:
`$order["lines"] = array::push($order["lines"], $line)`.

### `pop($list)` and `array::pop($list)` are deprecated — write `$list[-1]` and `array::slice`

`pop($list)` changed the variable it was given, like `push()`. `array::pop($list)` did something
else than its name says: it returned the last element and removed nothing. The one way to write
both:

```
$last = $list[-1]                      // the last element (an empty list is an error)
$list = array::slice($list, 0, -1)     // all but the last (an empty list stays empty)
```

`$list = array::slice($list, 0, -1)` is compiled to an in-place removal (no copy), as
`$list = array::push($list, $x)` is to an in-place append. In this release `pop()` and
`array::pop()` still work; each file that uses them gets one warning per function — at load in the
log, and from `lk --check` as `WARN … [pop-deprecated]` and `WARN … [array-pop-deprecated]`. A later
release will make them an error.

One difference to check: on an empty list `pop()` and `array::pop()` returned `null`, while
`$list[-1]` stops with an error. Test `count($list) > 0` first where the list can be empty.

### `lk fix` rewrites `push`, `pop` and `array::pop`

`lk fix app.lk lib/*.lk` rewrites the deprecated calls in place; `lk fix --check` lists what it
would change and exits 1 if anything would (for CI). With no file it reads standard input and writes
the result to standard output, like `lk fmt`.

| Before | After |
| --- | --- |
| `push($l, $x)` (a statement) | `$l = array::push($l, $x)` |
| `pop($l)` (a statement) | `$l = array::slice($l, 0, -1)` |
| `$v = pop($l)` | `$v = $l[-1]` and, on the next line, `$l = array::slice($l, 0, -1)` |
| `array::pop($l)` (anywhere) | `$l[-1]` |

The list may be a variable or a path (`$m["rows"]`, `$u.tags`). Only those calls are changed:
other lines, comments and formatting stay as they are, and running `lk fix` again changes nothing.
Each `$v = pop(...)` and `array::pop(...)` rewrite prints a `NOTE` with its file and line, because
of the empty-list difference above. A call inside a larger expression (`print(pop($l))`,
`if (push($l, $x) > 0)`) is left alone and reported as `file:line: not rewritten: <reason>`; `lk fix`
then exits 1. Rewrite those by hand.

The new form calls `array::`, so a file without `use array` gets that line at the top (after a
`#!` line).

`$l = array::push($l, $x)` and `$l = array::slice($l, 0, -1)` are done in place and, until now, ran
without `use array`, while `$m["k"] = array::push($m["k"], $x)` stopped with
`Module 'array' not loaded.`. In this release the in-place form still runs without `use array` but
warns: once per place at run time in the log, and from `lk --check` as `WARN … [use-array-missing]`.
A later release, together with the `push`/`pop` error, makes it an error. Add `use array` (or run
`lk fix`). One more difference: `push($m["new"], $x)` created a missing key, while
`$m["new"] = array::push($m["new"], $x)` stops with an error when `"new"` is not in the map. Set the
key to `[]` first where it can be missing.

## Calls

### A call gives a function the arguments it declares — error at run time

Calling a function with too many arguments, or without an argument for a parameter that
has no default, is an error. The tree-walk engine always did this; the default engine
accepted the call, dropped the extra arguments and made the missing parameter null.

```
function price($amount, $currency) { ... }
price(10)          # 1.0.x, default engine: $currency is null.  Now: error.
```

A parameter with a default is optional, and a variadic function (`...$rest`) takes any
number above its required ones. The same rule holds when the runtime calls your callback:
`array::map`, `array::filter` and the search functions give one argument, `array::reduce`
and `array::sort` two, `http::stream` two.

`lk --check file.lk` lists the calls it can see (a named function called by name in the same
file) as `WARN ... [arg-count]`.

Route handlers keep their own contract: a handler may declare the path parameters of its
route as its own parameters, in order, or declare none and read them with
`request::param("name")`.

## Scope

### A block scopes its variables at the top level too — error at run time

A variable first assigned inside a block (`if`/`else`, `for` including its init, `while`,
`foreach`, `try`/`catch`, `switch`, a bare `{ }`) is gone when the block ends. Inside a
function this was always so. At the top level of a file the default engine kept the
variable as a global, while the tree-walk engine did not:

```
if ($debug) { $level = "verbose" } else { $level = "quiet" }
print($level)      # 1.0.x, default engine: prints.  Now: Undefined variable: $level
```

Declare the variable before the block; the block then assigns the one outside:

```
$level = "quiet"
if ($debug) { $level = "verbose" }
```

### A function cannot change a variable outside it — error at load

A function — named, a closure, a route handler, or one that comes from `use "file.lk"` —
cannot change a top-level variable in place. Assigning to an element or a field, `+=`, `.=`
or `++` on an element, `++`/`--` on the variable, `push()` and `pop()` were allowed in 1.0.x
and changed the top-level variable; now the program does not start:

```
Error: line 4: closure changes $memo, a variable outside it (an element or field of it is assigned);
a function cannot change variables outside it — pass the value as a parameter and return the new value
```

Reading a top-level variable still works, and a plain `$x = …` inside a function makes a local
as before. This is the closure rule above, applied to every function.

A related trap is refused too. Inside a function, one name cannot be both the outer variable
(read) and a new local (assigned):

```
$hits = 0
function count_hit() {
    $hits = $hits + 1      # 1.0.x: makes a local, the outer $hits stays 0 — silently
    return $hits           # Now: error at load
}
```

```
Error: line 3: function count_hit() reads $hits from outside it and also assigns $hits; the assignment
makes a new local and leaves the outer $hits unchanged — pass the value as a parameter and return
the new value, or use another name
```

As in Python, the order does not matter: `$hits += 1`, `$hits = $hits + 1`, reading in one
branch of an `if` and assigning in the other, or reading on the first turn of a loop and
assigning later in it are all refused. So is reading a name after the block that first assigned
it has ended (there it is the outer variable): declare it before the block instead. A plain `$x = 5` with no read before it is still a
local; parameters, loop variables and a local updated after it was assigned (`$t = 0` then
`$t += 1`) are unaffected. The top level of a file is not a function: a block there updates the
outer variable as before.

A common case is a note kept for the current request in a top-level array:

```
# 1.0.x — a route writes the request's value into a top-level array
$memo = ["base" => ""]
function csrf_base() {
    if ($memo["base"] != "") { return $memo["base"] }
    $memo["base"] = make_base()          # Now: error at load
    return $memo["base"]
}
route("GET", "/form", function() { return view("form", ["token" => csrf_token(csrf_base())]) })
```

Carry the value through the call instead: compute it once in the handler, pass it to what
needs it, and return a new value where it changes.

```
# Now — the request's value lives in the handler and travels as a parameter
function csrf_base() { return make_base() }
route("GET", "/form", function() {
    $base = csrf_base()
    return view("form", ["token" => csrf_token($base)])
})
```

Do **not** move such a value to `app::set()`: that registry is one per process and every
request sees what another request stored there, so one user's value would reach the next user.
Per-request data belongs in local variables and parameters, per-user data in `session::`.

## Web

### The default 404 body is plain text — silent

When no route matches and the application has no handler of its own, the response is
`404 Not Found` as `text/plain`. 1.0.x answered with a JSON object. A client that parsed
that body must look at the status code, or the application must register its own 404
handler.

### Route handlers take path parameters by name — silent; an unknown name is an error at load

```
route("GET", "/c/{id}/{slug}", function($slug) { ... })
```

In 1.0.x path parameters were passed by position: `$slug` above silently received the
`id`, and a parameter the route does not have was silently null. Now each handler parameter
takes the path parameter of the same name, in any order and any subset; the others are read
with `request::param("name")`.

A handler parameter that is not a path parameter of its route stops the application at
startup, with the route and the names it has. In a `WS` or `SSE` route the first parameter
is the connection and can have any name.

Handlers written as in the documentation (`/users/{id}` with `function($id)`) are not
affected. A handler whose parameter names differ from the names in its path must be
renamed.

### Open connections: no total limit, and a default limit per address — silent

1.0.x had `LOOK_WS_MAX_CONN` and `LOOK_SSE_MAX_CONN` (1024 each until 1.0.14, off by default
from 1.0.15). LOOK has no limit on the total of open connections and no setting for one: the
operating system's open-file limit is the limit, and the server raises its own soft limit to
the hard limit at start. If one of the two settings is still set, the log says at start that it
is not used.

With no total limit, what keeps one source from taking every file descriptor is a limit per
address. When the server faces the internet directly — `LOOK_TRUSTED_PROXY` is not set — one
address may hold **1000** open WebSocket / SSE connections. The connection over that gets
`429`, and the address is written to the log once until it drops below. Ordinary requests are
not counted. Behind a reverse proxy every connection comes from the proxy's address, so the
default does not apply there: limit per address in the proxy. `LOOK_HTTP_MAX_CONNS_IP=N`, when
set, replaces the default and counts every connection of an address.

What can change for an application: more than 1000 clients behind one address (a large
office, a mobile carrier) that all keep a WebSocket open to a server with nothing in front of
it — the 1001st gets `429`. Set `LOOK_HTTP_MAX_CONNS_IP` to a higher number in that case.

### `http::stream`: the callback takes and returns its state — error at run time

The callback is called as `$callback($chunk, $state)` and what it returns is the state for
the next call. The first state is `$opts["state"]` (null if absent) and the last one is in
the response as `state`. A callback declared with one parameter must add the second.

This replaces keeping the unfinished line in a captured variable, which no longer loads:

```
# 1.0.x
$buf = ["rest" => ""]
http::stream("GET", $url, "", [], function($chunk) use ($buf) { $buf["rest"] = ... })

# Now
http::stream("GET", $url, "", [], function($chunk, $rest) { ...; return $new_rest },
             ["state" => ""])
```

### Handles are shared, and that is the way to share

Channels, WebSocket and SSE connections and database connections are handles, not values:
copying one gives another reference to the same thing, and a closure that captured a
channel can send on it. They are the deliberate way to share state.

They are not isolated between requests. A channel created at the top level of a web
application and used by a route is the same channel for every request and every worker.
Use that when requests are meant to talk to each other; do not use a handle to get around
the closure rule inside one request — pass the value in and return the new one.

### `channel(0)` is unbuffered, and a deadlock is an error — was silent

`channel(0)` is what the docs always said it was: unbuffered, as in Go — `send()` waits until a
`receive()` takes the value, so a producer never runs ahead of its consumer. In 1.0.x it was an
unlimited buffer on the command line and 1,048,576 places on the web, so memory grew without
bound behind a slow consumer. `channel()` keeps its 128 places and `channel(N)` its N; a negative
or non-integer size is an error everywhere (the web used to fall back to 128 without a word).

On the command line, when the script and every `parallel()` task wait on channels and no timer is
left to wake one, the script stops with `deadlock: the script and every parallel() task are
waiting on a channel, and nothing is left that could send or receive` (with the call chain)
instead of hanging for ever. `send()` on `channel(0)` with no other task to receive is the usual
cause: receive in another task, or use a buffered channel.

### Closing a channel wakes its waiting senders — was a hang

`close()` woke only receivers: a `send()` waiting on a full channel stayed blocked for ever. Now
it wakes and gets `send on closed channel`, as in Go.

### A call to a module function that does not exist stops the application at startup

```
route("GET", "/report", function() { return response::text(string::uper($title)) })
```

```
Error: route GET:/report calls string::uper(), which does not exist — check the spelling of
the module and the function.
```

In 1.0.x the server started, put that route on the tree-walk engine with a warning, and the
mistake showed on the first request that reached the line. `lk --check` reports the same for
the core modules (`CHECK … [undefined-function]`, exit status 1).

### Job handlers and top-level timers: their own request, on the VM — silent

A job handler (`jobs::worker`) and a timer armed at the top level now run like a request of
their own: on the VM, with the top-level variables at their declared values.

- A handler started from inside a request — a route that calls `jobs::run(0)` — used to share
  that request: `request::get(...)` in the handler read the caller's parameters, and
  `response::status(...)` or `response::header(...)` in the handler changed the caller's
  response. The handler has its own context now and the request keeps its own. Pass what the
  handler needs in the job's payload.
- The callbacks used to run on the tree-walk engine even when the application ran on the VM.
  Nothing changes in what they compute; loop-heavy handlers are much faster (measured:
  4.2 s → 0.08 s for one job).

### A job handler returns `true` or `false`, and a retry waits — was silent

```
jobs::worker("mail", function($job) {
    mail::send(...)          # 1.0.x: no `return` counted as failed and the job was run again
})                           #         at once — three mails. Now: an error in the log,
                             #         the job is marked failed and is NOT run again.
```

- `return true` — done. `return false`, or an error — failed, tried again later up to the
  job's limit. Anything else is a mistake of the handler: one `ERROR` line names the queue
  and what was returned, and the job is not repeated. Make every handler end with
  `return true` or `return false`.
- A retry waits. In 1.0.x a failed job was tried again immediately, all tries in the same
  pass. Now the next try comes after 30 seconds, then 60, then 120 (the base is
  `LOOK_JOBS_RETRY_SECONDS`; at most an hour). This also holds for `jobs::fail($id)` called
  by hand: `jobs::next` does not return that job again until its wait is over.

### A session is at most 1 MB — new limit

`session::set` that would make the session larger than `LOOK_SESSION_MAX_BYTES` (default
1048576 bytes, 1 MB) throws an error naming the limit. Nothing is written, and nothing is cut:
the session keeps what it had. The limit is the same for the file and the Redis driver. In
1.0.x a session had no limit of its own, so a visitor could grow their session to megabytes,
read on every request; a few could fill Redis's memory.

A session normally holds a few kilobytes (who is logged in, a cart). Keep large data in the
database and store its id in the session.

### Redis sessions: an unreachable or silent Redis is an error — was silent

With `LOOK_SESSION_DRIVER=redis`, 1.0.x swallowed every Redis error: a Redis that was down
gave an empty session (the user looked logged out) and `session::set` lost its data without a
word. A Redis that accepted the connection but never answered held the request forever.

Now a Redis error reaches the request as an error (`session: Redis: …`). Unless the
application catches it with `try`/`catch`, the error is written to the log and the visitor gets
`503 Service Unavailable` with a short plain-text page (not a `500`: the application is not at
fault). Connecting, sending and every reply have a time limit:
`LOOK_REDIS_TIMEOUT_MS`, default 3000 ms. When it runs out the request gets an error naming
the limit and that connection is closed and not reused; the next request opens a new one.
Session connections are taken from a pool per request and opened when needed.

### Every application that uses cookies is protected against CSRF — new, breaking

If your program uses `session::`, `csrf::` or `cookie::`, every `POST`, `PUT`, `PATCH` and
`DELETE` request must now carry a CSRF token; without one it gets `403` before `before_route`
and the route run, and the log names the request and what to change. 1.0.x left this to each
application, and a route that forgot the check was open without a word. Programs that do not use
cookies (token APIs) are not affected.

What to change:

- Put `csrf::field()` inside every form, including forms that upload files.
- Send `csrf::token()` in an `X-CSRF-Token` header from `fetch`/AJAX requests.
- Exempt webhooks and token APIs, which do not use cookies, with `csrf::exempt("/webhooks/stripe")`
  or `csrf::exempt("/api/*")` at the top of the program. A request let through this way cannot
  use `session::` or `cookie::`, read the `Cookie` header (`request::header("Cookie")`, and under
  CGI `env("HTTP_COOKIE")`) or write a `Set-Cookie` header — that is an error; `request::headers()`
  leaves the `Cookie` header out (reading a cookie there would authenticate a
  request from another site; setting or deleting one could log the visitor in or out). A route
  that needs to know the user stays protected; a webhook verifies its signature instead. A `GET`
  on the same path and every protected route use cookies as before.
- Set `LOOK_SECRET`: at least 32 characters, the same on every server (`openssl rand -hex 32`).
  A program that uses cookies does not start without it. While changing it, put the old value in
  `LOOK_SECRET_PREVIOUS`. The Linux installer creates it; with Docker pass it with
  `-e LOOK_SECRET=…` or `--env-file`.

Nothing is stored on the server: the token's base is in a signed cookie (`look_csrf`,
`__Host-look_csrf` over HTTPS). `session::regenerate()` and `session::destroy()` give a new
token base. If your 1.0.x application had its own token in the session, remove that code.

### CGI: request headers reach the application — was silent

Under `lk-cgi`, `request::header()` always returned `null` (the web server's `HTTP_*` variables
were not read), so an `Authorization` header or any other header was invisible. Headers now
reach the application as under FastCGI and `--mode http`.

### `request::scheme()` and `request::host()` — new

The scheme and host the client asked for. Behind a reverse proxy they come from
`X-Forwarded-Proto` / `X-Forwarded-Host` only when the proxy is in `LOOK_TRUSTED_PROXY` — the
rule `request::ip()` already follows. An application that read these headers itself with
`request::header(...)` let any client choose them; use these two functions instead.

### CGI over HTTPS: the session cookie is `Secure` — was silent

`lk-cgi` never read the web server's `HTTPS` variable, so on an HTTPS site the session cookie
went out without `Secure` (with a warning in the log on every request). It now follows the
connection, as under FastCGI and `--mode http`. LOOK 1.0.43 has the same fix.

### Stop and restart let the requests in progress finish — silent

In 1.0.x `SIGTERM` (`systemctl stop` / `restart`, a deploy, a Plesk update) ended `lk-fcgi` at
once: a request in progress was cut and the client saw a broken connection. Now, on `SIGTERM` or
`SIGINT`, `lk-fcgi` (`--mode http`, FastCGI over TCP and under `mod_fcgid`) stops accepting
connections, closes idle keep-alive connections, lets the requests in progress finish (their
responses say `Connection: close`), closes its database connections and exits with code 0. A
request still running after 30 seconds is cut and the exit code is 1; a second signal stops at
once. WebSocket and SSE connections are closed when the requests have finished; each open
WebSocket gets a close frame with code 1001 (Going Away), so a client can tell a server restart
from a broken connection (1006) and reconnect.

### One request can no longer use up the server's memory — new limit

In 1.0.x nothing limited memory: one request that kept growing a list or a string (a loop with
a wrong condition, a huge upload decoded at once) made the kernel kill `lk-fcgi` within a
second in a 512 MB container, and every other request on the server failed with it. Now the
server has a memory limit: by default 80% of the container's memory limit (systemd
`MemoryMax`, Docker `--memory`), or 1 GiB when there is none; the startup log states it.
`LOOK_MEMORY_LIMIT` changes it (`512MiB`, `2GiB`, bytes, or `off`).

- One request may use half of the limit, at most 256 MiB. A request that goes over is stopped
  and gets `500`; the log says `the request would use more than 256 MiB of memory and was
  stopped` with the line. Keep large data out of memory: stream it, page through it, or store it.
- At 90% of the limit new requests get `503` with `Retry-After: 1`; the requests in progress go
  on. At the limit the request using the most memory is stopped and gets `503`; what it did
  before stopping (a database write, for example) is not undone, and the log says so.
- The stop cannot be caught with `try`/`catch`.
- A script run with `lk` has no limit unless `LOOK_MEMORY_LIMIT` is set; then the limit applies
  to the whole program (there is no per-request budget on the command line).
- Plesk: each site's service now has a memory limit (systemd `MemoryMax`), set when the
  extension is updated: a quarter of the server's memory, at most 1G, at least 256M. Change it
  per site in the panel (**Configure → Memory limit**: `512M`, `2G`, `auto` or `off`).

### Workers follow the usable CPUs; database connections open as needed — silent

1.0.x started CPUs × 4 worker threads (at most 64) and opened one database connection per
worker at `db::connect`. With fiber dispatch (`--mode http` on Linux, the default) a worker runs
other requests while one waits on the database or the network, so LOOK starts as many workers
as there are usable CPUs — the CPUs the process may run on (`taskset`, systemd `CPUAffinity=`,
container cpuset) and a CPU quota, like Go's `GOMAXPROCS`. 1.0.x counted every CPU of the
machine. Measured on 8 CPUs, against 1.0.x's 32 workers: the same or higher throughput and a
much lower tail latency (p99 1.4 ms instead of 14 ms on a trivial route, 59 ms instead of 113 ms
on a CPU-bound one), 42 threads instead of 114. FastCGI, Windows and `LOOK_FIBER_DISPATCH=0`,
where a thread waits for its request, keep CPUs × 4.

The pool no longer follows the workers. `db::connect` opens one connection — a wrong password
or an unreachable server still stops the start — and the rest open when requests need them, up
to `LOOK_DB_POOL_SIZE` (default 4 × usable CPUs, 8–64; SQLite 4). `--workers`, `LOOK_WORKERS`
and `LOOK_DB_POOL_SIZE` are applied as given; set them as before if you tuned them for 1.0.x.

`LOOK_DB_ASYNC_THREADS` is gone. In 1.0.x it started a set of threads (one per worker by
default) that nothing ever used. LOOK does not start them; if the variable is still set, the
server logs a warning at start and otherwise ignores it.

### The SMTP server offers STARTTLS

With `LOOK_SMTP_CERT` / `LOOK_SMTP_KEY` set, the embedded SMTP server advertises and performs
STARTTLS on port 25 and on the submission port. 1.0.x did not offer it (its STARTTLS never
answered after the handshake and was withdrawn in 1.0.18): it accepted mail in plain text and,
with a certificate set, refused AUTH on the submission port. Now on the submission port AUTH
and MAIL are accepted after STARTTLS (before it: `530 Must issue a STARTTLS command first`), and
lines sent in plain text together with STARTTLS are discarded (RFC 3207). Without a
certificate nothing changes: mail is accepted in plain text and AUTH is offered to connections
from this machine only.

### The SMTP server only receives; DKIM signing is gone

The embedded SMTP server has no outgoing delivery. In 1.0.x it still answered `250` when a
logged-in client addressed another domain, wrote the message to `LOOK_MAIL_DIR` and never sent it.
Now every recipient outside `LOOK_SMTP_LOCAL_DOMAINS` (or `LOOK_MAIL_DOMAIN`) is refused with
`550` at `RCPT TO`, logged in or not. With neither set, every recipient is refused. Send outgoing
mail with `mail::` and a provider.

DKIM signing was removed with it: `LOOK_SMTP_DKIM_DOMAIN`, `LOOK_SMTP_DKIM_SELECTOR` and
`LOOK_SMTP_DKIM_KEY_FILE` are ignored, and a warning is logged at start if one is still set.
Your provider signs for your domain.

### The SMTP server takes mail only for defined users — define your recipients before upgrading

A recipient of the embedded SMTP server must now be a mail user:

- with `LOOK_MAIL_USER_DB` or `LOOK_SMTP_USER_DB`: an address with `active=1` in `mail_users`;
- otherwise the address in `LOOK_MAIL_USER` (a full address such as `info@example.com`).

Every other recipient gets `550 5.1.1 No such user here` (`451` while the database cannot be
reached). **A setup that only sets a local domain and no user receives nothing after the upgrade;**
a warning at start says so. If you collected mail for arbitrary addresses, define each one: there
are no aliases or catch-all. Mail already in other directories under `LOOK_MAIL_DIR` stays there.
A message is now stored under the address as the user is defined, not as the sender typed it.

### A mailbox of the SMTP server holds at most 1 GB

The embedded SMTP server now answers `552 5.2.2 Mailbox full` for a mailbox that has reached
`LOOK_MAIL_QUOTA_MB` megabytes (default `1024`). A mailbox that is already larger gets no new mail
after the upgrade: raise the limit, or set `0` for none, before upgrading.

### `mail::send` with `SMTP_TLS=none` sends a login only to a loopback server — was any server

In 1.0.x, `SMTP_TLS=none` with `SMTP_USER` set sent the user name and password in clear text to
whatever server `SMTP_HOST` named, with only a warning in the log. Now, as Go's `net/smtp`
does, a login without TLS goes only to a server on `127.0.0.0/8` or `::1`. The check is made on
the address actually connected to, so a `localhost` that resolves elsewhere is refused too. To
any other server `mail::send` returns `ok: false` with a message that says why, and nothing is
sent — not the login, not the message. Sending without a login (`SMTP_USER` empty) in clear
text still works with any server. If you relied on the old behavior, use `SMTP_TLS=starttls`
(the default) or `implicit`.

### IMAP: an unsupported FETCH item is an error — was an empty answer

The embedded IMAP server (experimental) answered a FETCH that asked for an item it does not
support — `BODY.PEEK[]`, `BODY[HEADER.FIELDS (FROM)]`, `ENVELOPE` — with an empty result and
`OK`. It now answers `BAD FETCH item not supported: <item>` and lists the items it supports.

### MySQL: a failed session setup is logged — was silent

When a connection opens, LOOK removes `NO_BACKSLASH_ESCAPES` from the session's `sql_mode`. If the
server refused, the error was dropped. It is now a `WARN` line in the log; the connection is still
used. LOOK does not change any other part of `sql_mode` — the server's strict mode stays as the
server sets it.

### `use` cycles are an error at load — was silent

`a.lk` using `b.lk` that uses `a.lk` ran the main file twice; a cycle between included files was
skipped without a word. Now the program does not start and says which files form the cycle:

```
Error: use "a.lk": import cycle: a.lk -> b.lk -> a.lk (a file cannot use a file that uses it; move the shared code into a third file)
```

A file used by two others (a diamond) is still compiled once.

### WebSocket: binary messages; `ws::send` takes text only — error at run time

1.0.x sent every message as a text frame and delivered every message as a string, so binary
data could not be sent (a browser closes the connection on a text frame that is not valid UTF-8,
and the application never saw why) and an incoming binary message looked like text.

- `ws::send_binary($ws, $bytes)` and `ws::broadcast_binary($bytes)` send a binary frame.
- `ws::send` and `ws::broadcast` refuse bytes that are not valid UTF-8:
  `ws::send(): the message is not valid UTF-8 text; send binary data with ws::send_binary()`.
- A message handler may take a second parameter: `ws::on($ws, "message", fn($data, $binary) …)`;
  `$binary` is `true` for a binary message. A handler with one parameter works as before.
- An incoming text message that is not valid UTF-8 closes the connection with code 1007; the
  handler never sees it (1.0.x handed it over). A browser never sends one.
- A message is at most 16 MB, text or binary, in one frame or in parts (as before).

## Statements and the command line

### A line starting with `++` or `--` is a new statement — was an error

```
$x--
--$y        # 1.0.x: Parse Error "Expect ';'"; Now: decrements $y
```

A line that starts with `+` or `-` continues the expression of the line before; that is
unchanged. A line that starts with `++` or `--` used to be taken the same way and failed to
parse. It is a statement of its own now. Nothing that parsed before changes meaning.

### `++` and `--` work on an element or a field — was an error

`$count["views"]++`, `++$cart.items`, `$grid[$y][$x]--` were refused ("++/-- requires a
variable"). They mean what they mean on a variable: the postfix form yields the old value,
the prefix form the new one. A missing key is an error, as it is for `+=`.

### One engine: the VM — error at load

1.0.x had two engines, the VM and a slower tree-walk interpreter, and fell back to the
second when the VM could not run something. LOOK runs only on the VM, on the web server
and on the command line.

- A program the VM cannot compile does not run. The web server does not start (exit
  status 1); `lk` prints the reason and exits with status 1, before any output. An included
  file is named: `Error: use "lib/big.lk": a call has more than 65534 arguments`. In 1.0.x
  the whole program ran on the tree-walk engine instead, about 40 times slower.
- `LOOK_BYTECODE=0` and `LOOK_CLI_VM=0` are ignored, with one `WARN` line. `LOOK_VM_STRICT`
  changes nothing.
- A call to a module function that does not exist is refused before anything runs, on the
  command line as on the web server (`Error: string::uper() does not exist`).
- A script that loads its own files with `use "file.lk"` runs on the VM from the command
  line too (measured on a loop-heavy included function: 3.7 s → 0.07 s).
- A struct declared again with different fields in an included file is an error.

### Code that silently did nothing stops the program — error at load

```
array::push($notes, $note)          # Now: error — the result is not used
$notes = array::push($notes, $note) # what was meant
```

- The result of a pure built-in is thrown away: `array::push` returns a new array and does
  not change the one you pass, so the line did nothing. The message names the line (and the
  included file). The rule covers built-ins that change nothing and have no other effect —
  `string::`, `math::`, `type::`, `array::` functions without a callback, encoders, hashes,
  date arithmetic, `count()`, `strtoupper()`, `join()` … Built-ins that take a callback
  (`array::map`) or that are called to see whether they throw (`json::decode`,
  `date::parse`) are not in it, and neither is the bare `push()`, which changes its array.
- A route on the path the server answers itself — `GET /health`, or the path in
  `LOOK_HEALTH_PATH` — never ran: the server replied before the application. The application
  does not start; use another path or move the health check with `LOOK_HEALTH_PATH`.

1.0.26 reports both with a warning and runs the program.

### `lk-cgi` uses the web server's engine — silent

`lk-cgi` (the binary Apache and Plesk run once per request) ran the whole script on the
tree-walk engine for every request. It now uses the same engine as `lk-fcgi`: the top level
runs once on the VM, then the request is dispatched. A program behaves the same under CGI and
FastCGI.

- What the VM refuses at load (see above) is a `500` with the reason in the development
  error body.
- A route that both prints and returns a `response::` value answers with the `response::`
  body only, as `lk-fcgi` does (CGI wrote both, one after the other).
- A request that succeeds writes nothing to stderr — Apache's error log — as before.
- CGI starts a new process for every request, and LOOK checks and compiles the whole program
  each time (measured on a mid-size application: about 12 ms per request; 8 ms on the tree-walk
  engine, which ran only the matched route). When speed matters, use `lk-fcgi`: it loads the
  program once and keeps it.

### `lk test` and `lk repl` run on the VM — error at load

Test files and REPL lines used to run on the tree-walk engine, so a test did not exercise the
engine the program runs on. They run on the VM now, with the same built-ins as `lk`:

- A test file is a LOOK program like any other: what the VM refuses at load (a discarded
  pure result, a module function that does not exist, `assert::eqq`) is reported as
  `(load error)` before any test runs.
- Nothing else changes in `lk test`: `test()`, the `assert_*()` functions, `use assert` with
  `assert::eq`, `before_each` / `after_each`, each test starting from the file's top-level
  state, the output and the exit status.
- `lk repl`: values, variables and functions behave as before. `:vars` lists variables as
  `$name` (it printed `$$name`) and now lists functions too, as `name()`.

### Callbacks on the command line: on the VM, output on stdout — silent

A job handler (`jobs::worker` + `jobs::run`), a timer callback and a `parallel()` task run
on the VM from the command line too; in 1.0.x a script that used `jobs::worker` or `timer::`
ran on the tree-walk engine as a whole. Their `print` output reaches stdout; the tree-walk
engine threw it away (fixed in 1.0.28 as well). `ws::` and `sse::` on the command line are an
error: they belong to a web application.

### A script ends when its last line has run — a warning names what was left — silent

```
timer::after(400, function() { print("later") })
timer::wait()               # wait for timer::after callbacks (at most 5 s; timer::wait(ms))
```

The program's life is its top level, as in Go and Rust: when the script ends, the process
ends, and a timer that has not fired yet does not run. In 1.0.x such a timer was lost
without a word. Now one `WARN` line says how many `timer::after` callbacks never ran and how
many `timer::every` timers were still set. To wait, write it: `timer::wait([ms])` waits until
every `timer::after` callback has run and returns `true`, or `false` when `ms` (default 5000)
runs out — the same shape as `parallel::wait`. It does not wait for `timer::every`, which does
not end; stop one with `timer::cancel($id)`. In a web application `timer::wait()` is an error:
a request does not wait for timers.

`parallel()` follows the same rule. In 1.0.x the command line waited up to 5 seconds for
tasks still running when the script ended, without saying so. Now a task still running stops
with the script and one `WARN` line names it; to let it finish, call `parallel::wait([ms])`
before the end. A script that collects its tasks' results with `receive()` already waits for
them and is not affected.

## Packages

### look.lock lines carry a checksum, and a mismatch stops the install — new

`lk install` now writes a content checksum after the commit, like Go's `go.sum`:

```
"ali/look-stripe" = "main@a3f8c21d0123456789abcdef0123456789abcdef h1:Xq3n...="
```

When the commit being installed already has a checksum in look.lock and the downloaded files
differ from it, `lk install` stops with an error that names the package, the checksum in
look.lock and the downloaded one, and installs nothing. A look.lock written by 1.0.x has no
checksums; it keeps working, and the first `lk install` adds one per package (one line says so).
Commit the updated look.lock. `lk install --locked` (CI, production) never writes look.lock and
stops on a line without a checksum, so run `lk install` once first. An `lk` from 1.0.x cannot read a line with a checksum.

Installs no longer delete the old package first: the new one is extracted beside it and
swapped in only when it is complete, so a failed download, a corrupt archive or a checksum
mismatch leaves the installed package as it was (`lk module install` too). A file in the
archive that does not extract is now an error; 1.0.x skipped it and reported success.

## Already in 1.0.x

These arrived in 1.0.x releases; they are listed because a
program coming from 1.0.0 meets them at the same time.

- Single-quoted strings are raw: `'{$x}'` is the literal text (1.0.1).
- Runtime messages are English, and JSON error bodies use the keys `error` and `code`
  (1.0.6). When `lk-cgi` or `lk-fcgi` cannot run the script, that body also carries the old keys `hata` and `kod`; they are
  deprecated and will be removed in the release that turns the `push()`/`pop()` warnings into
  errors.
- A custom 404 handler keeps status 404 (1.0.7).
