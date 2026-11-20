"""Static text parser for KubeJS server scripts (best effort).

SECURITY: scripts are untrusted. Nothing here executes JavaScript. The scripts are
tokenised and parsed into a small AST by hand, and literal values / template strings /
simple loops are expanded statically. Unknown values become UNK.
"""
import re

UNK = "\u0000"  # marker for an unresolved piece of a string


class Unknown:
    def __repr__(self):
        return "UNK"


U = Unknown()

TOKEN_RE = re.compile(r"""
 (?P<ws>\s+)
|(?P<lc>//[^\n]*)
|(?P<bc>/\*.*?\*/)
|(?P<tpl>`(?:\\.|[^`\\])*`)
|(?P<str>'(?:\\.|[^'\\\n])*'|"(?:\\.|[^"\\\n])*")
|(?P<num>\d+\.?\d*(?:[eE][+-]?\d+)?[bBdDfFlLsS]?)
|(?P<id>[A-Za-z_$][A-Za-z0-9_$]*)
|(?P<p>=>|===|!==|\.\.\.|\?\?|\?\.|&&|\|\||==|!=|<=|>=|\+\+|--|[{}()\[\];,.:?+\-*/%<>=!&|^~@])
""", re.X | re.S)


def tokenize(src):
    toks = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        # regex literal heuristic
        if c == "/" and i + 1 < n and src[i + 1] not in "/*":
            prev = toks[-1] if toks else None
            if prev is None or (prev[0] == "p" and prev[1] in "(,:=[{!&|?;") :
                j = i + 1
                incls = False
                while j < n and src[j] != "\n":
                    if src[j] == "\\":
                        j += 2
                        continue
                    if src[j] == "[":
                        incls = True
                    elif src[j] == "]":
                        incls = False
                    elif src[j] == "/" and not incls:
                        break
                    j += 1
                if j < n and src[j] == "/":
                    k = j + 1
                    while k < n and src[k].isalpha():
                        k += 1
                    toks.append(("re", src[i + 1:j]))
                    i = k
                    continue
        m = TOKEN_RE.match(src, i)
        if not m:
            i += 1
            continue
        kind = m.lastgroup
        v = m.group()
        i = m.end()
        if kind in ("ws", "lc", "bc"):
            continue
        if kind == "str":
            toks.append(("str", unescape(v[1:-1])))
        elif kind == "tpl":
            toks.append(("tpl", v[1:-1]))
        elif kind == "num":
            try:
                toks.append(("num", float(v.rstrip("bBdDfFlLsS")) if re.search(r"[.eE]", v) else int(v.rstrip("bBdDfFlLsS"))))
            except Exception:
                toks.append(("num", 0))
        else:
            toks.append((kind, v))
    return toks


def unescape(s):
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), s)


class ParseError(Exception):
    pass


PREC = {"??": 1, "||": 2, "&&": 3, "==": 4, "===": 4, "!=": 4, "!==": 4, "<": 5, ">": 5, "<=": 5, ">=": 5,
        "+": 6, "-": 6, "*": 7, "/": 7, "%": 7}


class Parser:
    def __init__(self, toks, i=0):
        self.t = toks
        self.i = i

    def peek(self, o=0):
        j = self.i + o
        return self.t[j] if j < len(self.t) else ("eof", "")

    def isp(self, v, o=0):
        t = self.peek(o)
        return t[0] == "p" and t[1] == v

    def expect(self, v):
        if not self.isp(v):
            raise ParseError("expected %s got %r at %d" % (v, self.peek(), self.i))
        self.i += 1

    def match_close(self, i, open_, close):
        depth = 0
        n = len(self.t)
        while i < n:
            t = self.t[i]
            if t[0] == "p":
                if t[1] == open_:
                    depth += 1
                elif t[1] == close:
                    depth -= 1
                    if depth == 0:
                        return i
            i += 1
        raise ParseError("unbalanced " + open_)

    def expr(self):
        left = self.binary(1)
        t = self.peek()
        if t[0] == "p" and t[1] == "?":
            self.i += 1
            a = self.expr()
            self.expect(":")
            b = self.expr()
            return ("cond", left, a, b)
        if t[0] == "p" and t[1] == "=":
            self.i += 1
            return ("assign", left, self.expr())
        return left

    def binary(self, minp):
        left = self.unary()
        while True:
            t = self.peek()
            if t[0] == "p" and t[1] in PREC and PREC[t[1]] >= minp:
                op = t[1]
                self.i += 1
                right = self.binary(PREC[op] + 1)
                left = ("bin", op, left, right)
            else:
                break
        return left

    def unary(self):
        t = self.peek()
        if t[0] == "p" and t[1] in ("!", "-", "+", "~", "...", "++", "--"):
            self.i += 1
            e = self.unary()
            return ("un", t[1], e)
        if t[0] == "id" and t[1] in ("typeof", "await", "void"):
            self.i += 1
            return ("un", t[1], self.unary())
        if t[0] == "id" and t[1] == "new":
            self.i += 1
            e = self.postfix()
            return ("new", e)
        return self.postfix()

    def args(self):
        self.expect("(")
        out = []
        while not self.isp(")"):
            out.append(self.expr())
            if self.isp(","):
                self.i += 1
            elif not self.isp(")"):
                raise ParseError("bad args at %d %r" % (self.i, self.peek()))
        self.expect(")")
        return out

    def postfix(self):
        e = self.primary()
        while True:
            if self.isp("."):
                self.i += 1
                t = self.peek()
                if t[0] not in ("id",):
                    raise ParseError("bad member")
                self.i += 1
                e = ("member", e, t[1])
            elif self.isp("?."):
                self.i += 1
                t = self.peek()
                if t[0] == "id":
                    self.i += 1
                    e = ("member", e, t[1])
                elif self.isp("("):
                    e = ("call", e, self.args())
                else:
                    raise ParseError("bad ?.")
            elif self.isp("("):
                e = ("call", e, self.args())
            elif self.isp("["):
                self.i += 1
                idx = self.expr()
                self.expect("]")
                e = ("index", e, idx)
            else:
                break
        return e

    def arrow_or_none(self):
        # at '(' : check for arrow
        try:
            close = self.match_close(self.i, "(", ")")
        except ParseError:
            return None
        nxt = self.t[close + 1] if close + 1 < len(self.t) else ("eof", "")
        if nxt == ("p", "=>"):
            params = [t[1] for t in self.t[self.i + 1:close] if t[0] == "id"]
            # strip default/destructure noise: keep ids at depth 0 only (approx)
            self.i = close + 2
            return self.arrow_body(params)
        return None

    def arrow_body(self, params):
        if self.isp("{"):
            close = self.match_close(self.i, "{", "}")
            node = ("fn", params, (self.i + 1, close))
            self.i = close + 1
            return node
        e = self.expr()
        return ("fn", params, ("expr", e))

    def primary(self):
        t = self.peek()
        k, v = t
        if k == "str":
            self.i += 1
            return ("str", v)
        if k == "tpl":
            self.i += 1
            return ("tpl", v)
        if k == "num":
            self.i += 1
            return ("num", v)
        if k == "re":
            self.i += 1
            return ("re", v)
        if k == "id":
            if v == "function":
                self.i += 1
                if self.peek()[0] == "id":
                    self.i += 1
                close = self.match_close(self.i, "(", ")")
                params = [x[1] for x in self.t[self.i + 1:close] if x[0] == "id"]
                self.i = close + 1
                c2 = self.match_close(self.i, "{", "}")
                node = ("fn", params, (self.i + 1, c2))
                self.i = c2 + 1
                return node
            if v == "async":
                self.i += 1
                return self.primary()
            if self.isp("=>", 1):
                self.i += 2
                return self.arrow_body([v])
            self.i += 1
            return ("id", v)
        if k == "p":
            if v == "(":
                a = self.arrow_or_none()
                if a:
                    return a
                self.i += 1
                e = self.expr()
                self.expect(")")
                return ("paren", e)
            if v == "[":
                self.i += 1
                items = []
                while not self.isp("]"):
                    if self.isp(","):
                        self.i += 1
                        continue
                    items.append(self.expr())
                    if self.isp(","):
                        self.i += 1
                self.expect("]")
                return ("arr", items)
            if v == "{":
                return self.obj()
        raise ParseError("unexpected %r at %d" % (t, self.i))

    def obj(self):
        self.expect("{")
        d = []
        while not self.isp("}"):
            if self.isp(","):
                self.i += 1
                continue
            if self.isp("..."):
                self.i += 1
                self.expr()
                d.append((None, ("unk",)))
                continue
            t = self.peek()
            if t[0] in ("id", "str", "num"):
                key = t[1]
                self.i += 1
            elif self.isp("["):
                self.i += 1
                ke = self.expr()
                self.expect("]")
                key = ("computed", ke)
            else:
                raise ParseError("bad obj key %r" % (t,))
            if self.isp(":"):
                self.i += 1
                d.append((key, self.expr()))
            elif self.isp("("):  # method shorthand
                close = self.match_close(self.i, "(", ")")
                self.i = close + 1
                c2 = self.match_close(self.i, "{", "}")
                self.i = c2 + 1
                d.append((key, ("unk",)))
            else:
                d.append((key, ("id", key)))  # shorthand
        self.expect("}")
        return ("obj", d)


def flatten_chain(node):
    """Flatten a member/call chain to [('name', x) | ('call', name, args)]; returns None if not a pure chain."""
    segs = []

    def rec(n):
        if n[0] == "id":
            segs.append(("name", n[1]))
            return True
        if n[0] == "member":
            if not rec(n[1]):
                return False
            segs.append(("name", n[2]))
            return True
        if n[0] == "call":
            callee = n[1]
            if not rec(callee):
                return False
            # convert the trailing name into a call
            last = segs.pop()
            segs.append(("call", last[1], n[2]))
            return True
        if n[0] == "paren":
            return rec(n[1])
        return False

    return segs if rec(node) else None


# ---------------------------------------------------------------- evaluation (static, no JS run)

def split_count(s):
    m = re.match(r"^\s*(\d+)\s*x\s+(.*)$", s)
    if m:
        return int(m.group(1)), m.group(2).strip()
    return 1, s.strip()


def strip_components(s):
    i = s.find("[")
    return s[:i] if i > 0 and not s.startswith("#") else s


def get_components(s):
    i = s.find("[")
    return s[i + 1:s.rfind("]")][:160] if i > 0 and not s.startswith("#") and s.rstrip().endswith("]") else None


def eval_node(n, env, depth=0):
    """Evaluate to python value. Unknown -> U. Never runs code."""
    if depth > 30:
        return U
    k = n[0]
    if k == "str":
        return n[1]
    if k == "num":
        return n[1]
    if k == "tpl":
        return eval_tpl(n[1], env, depth)
    if k == "re":
        return ("regex", n[1])
    if k == "paren":
        return eval_node(n[1], env, depth + 1)
    if k == "arr":
        out = []
        for e in n[1]:
            if e[0] == "un" and e[1] == "...":
                v = eval_node(e[2], env, depth + 1)
                if isinstance(v, list):
                    out.extend(v)
                else:
                    out.append(U)
            else:
                out.append(eval_node(e, env, depth + 1))
        return out
    if k == "obj":
        d = {}
        for key, v in n[1]:
            if key is None:
                continue
            if isinstance(key, tuple):
                kk = eval_node(key[1], env, depth + 1)
                if not isinstance(kk, str):
                    continue
                key = kk
            d[str(key)] = eval_node(v, env, depth + 1)
        return d
    if k == "id":
        name = n[1]
        if name in env:
            return env[name]
        if name == "true":
            return True
        if name == "false":
            return False
        if name in ("null", "undefined"):
            return None
        return U
    if k == "member":
        base = eval_node(n[1], env, depth + 1)
        if isinstance(base, dict):
            return base.get(n[2], U)
        if isinstance(base, (list, str)) and n[2] == "length":
            return len(base)
        return U
    if k == "index":
        base = eval_node(n[1], env, depth + 1)
        idx = eval_node(n[2], env, depth + 1)
        try:
            if isinstance(base, list) and isinstance(idx, (int, float)):
                return base[int(idx)]
            if isinstance(base, dict) and isinstance(idx, str):
                return base.get(idx, U)
        except Exception:
            pass
        return U
    if k == "cond":
        c = eval_node(n[1], env, depth + 1)
        if isinstance(c, Unknown):
            return eval_node(n[2], env, depth + 1)  # assume mod loaded / first branch
        return eval_node(n[2] if c else n[3], env, depth + 1)
    if k == "bin":
        a = eval_node(n[2], env, depth + 1)
        b = eval_node(n[3], env, depth + 1)
        op = n[1]
        try:
            if isinstance(a, Unknown) or isinstance(b, Unknown):
                if op == "+" and (isinstance(a, str) or isinstance(b, str)):
                    return (a if isinstance(a, str) else UNK) + (b if isinstance(b, str) else UNK)
                return U
            if op == "+":
                if isinstance(a, str) or isinstance(b, str):
                    return fmt(a) + fmt(b)
                return a + b
            if op == "-":
                return a - b
            if op == "*":
                return a * b
            if op == "/":
                return a / b
            if op == "%":
                return a % b
            if op in ("==", "==="):
                return a == b
            if op in ("!=", "!=="):
                return a != b
            if op == "<":
                return a < b
            if op == ">":
                return a > b
            if op in ("||", "??"):
                return a if a else b
            if op == "&&":
                return b if a else a
        except Exception:
            return U
        return U
    if k == "un":
        v = eval_node(n[2], env, depth + 1)
        if n[1] == "-" and isinstance(v, (int, float)):
            return -v
        if n[1] == "!":
            return U if isinstance(v, Unknown) else (not v)
        return v if n[1] in ("+", "await") else U
    if k == "call":
        return eval_call(n, env, depth)
    if k == "fn":
        return ("fn", n[1], n[2])
    return U


def fmt(v):
    if isinstance(v, float) and v == int(v):
        return str(int(v))
    if isinstance(v, Unknown):
        return UNK
    return str(v)


def eval_tpl(raw, env, depth):
    out = []
    i = 0
    while i < len(raw):
        if raw.startswith("${", i):
            depth_b = 1
            j = i + 2
            while j < len(raw) and depth_b:
                if raw[j] == "{":
                    depth_b += 1
                elif raw[j] == "}":
                    depth_b -= 1
                j += 1
            inner = raw[i + 2:j - 1]
            try:
                toks = tokenize(inner)
                p = Parser(toks)
                node = p.expr()
                v = eval_node(node, env, depth + 1)
            except Exception:
                v = U
            out.append(fmt(v))
            i = j
        elif raw[i] == "\\" and i + 1 < len(raw):
            out.append(raw[i + 1])
            i += 2
        else:
            out.append(raw[i])
            i += 1
    return "".join(out)


def item_ref(v, count=None):
    """Convert an evaluated item-ish value to {'item'|'tag': id, 'count': n} or None."""
    if isinstance(v, dict) and ("item" in v or "tag" in v or "fluid" in v):
        return v
    if isinstance(v, dict) and v.get("__item__"):
        return v
    if isinstance(v, str):
        c, s = split_count(v)
        if count:
            c = count
        comp = get_components(s)
        s = strip_components(s)
        if s.startswith("#"):
            return {"tag": s[1:], "count": c}
        r = {"item": s, "count": c}
        if comp:
            r["comp"] = comp
        return r
    return None


def eval_call(n, env, depth):
    segs = flatten_chain(n)
    if segs:
        names = [s[1] for s in segs]
        # Item.of / Ingredient.of / Fluid.of etc
        if segs[0][0] == "name" and segs[0][1] in ("Item", "Ingredient", "Fluid", "Block") and len(segs) >= 2:
            call = segs[1]
            if call[0] == "call" and call[1] in ("of", "withCount"):
                args = [eval_node(a, env, depth + 1) for a in call[2]]
                base = args[0] if args else U
                if isinstance(base, str):
                    cnt = int(args[1]) if len(args) > 1 and isinstance(args[1], (int, float)) else None
                    r = item_ref(base, cnt)
                    if segs[0][1] == "Fluid":
                        if r and "item" in r:
                            r = {"fluid": r["item"], "count": cnt or r.get("count", 1000)}
                    rest = segs[2:]
                    # alt chain .or(x)
                    alts = [r]
                    for s in rest:
                        if s[0] == "call" and s[1] == "or" and s[2]:
                            o = eval_node(s[2][0], env, depth + 1)
                            alts.extend(flatten_alts(o))
                        elif s[0] == "call" and s[1] in ("withChance",) and s[2]:
                            c = eval_node(s[2][0], env, depth + 1)
                            if isinstance(c, (int, float)) and r:
                                r = dict(r)
                                r["chance"] = c
                                alts[0] = r
                        elif s[0] == "call" and s[1] in ("withCount",) and s[2]:
                            c = eval_node(s[2][0], env, depth + 1)
                            if isinstance(c, (int, float)) and r:
                                r = dict(r)
                                r["count"] = int(c)
                                alts[0] = r
                    if len(alts) > 1:
                        return alts
                    return r if r else U
                if isinstance(base, list):  # Ingredient.of([a,b])
                    return [x for b in base for x in flatten_alts(b)]
                return U
        if names[:2] == ["Platform", "isLoaded"]:
            return True
        if names[:2] == ["Math", "pow"] and segs[1][0] == "call":
            a = [eval_node(x, env, depth + 1) for x in segs[1][2]]
            try:
                return a[0] ** a[1]
            except Exception:
                return U
        if names[:2] == ["Math", "floor"] or names[:2] == ["Math", "round"] or names[:2] == ["Math", "ceil"]:
            a = [eval_node(x, env, depth + 1) for x in segs[1][2]]
            try:
                return int(a[0])
            except Exception:
                return U
    # passthrough conversions
    callee = n[1]
    if callee[0] == "member" and callee[2] in ("toJson", "toString", "asIngredient", "strongNBT", "weakNBT", "toLowerCase"):
        v = eval_node(callee[1], env, depth + 1)
        if callee[2] == "toLowerCase" and isinstance(v, str):
            return v.lower()
        return v
    if callee[0] == "member" and callee[2] in ("withChance", "withCount", "or"):
        base = eval_node(callee[1], env, depth + 1)
        args = [eval_node(a, env, depth + 1) for a in n[2]]
        if callee[2] == "or":
            return flatten_alts(base) + [x for a in args for x in flatten_alts(a)]
        if isinstance(base, dict) and args and isinstance(args[0], (int, float)):
            base = dict(base)
            base["chance" if callee[2] == "withChance" else "count"] = args[0]
            return base
        return base
    if callee[0] == "member" and callee[2] in ("split", ):
        v = eval_node(callee[1], env, depth + 1)
        a = eval_node(n[2][0], env, depth + 1) if n[2] else None
        if isinstance(v, str) and isinstance(a, str):
            return v.split(a)
    if callee[0] == "member" and callee[2] in ("concat",):
        v = eval_node(callee[1], env, depth + 1)
        if isinstance(v, list):
            out = list(v)
            for a in n[2]:
                x = eval_node(a, env, depth + 1)
                out.extend(x if isinstance(x, list) else [x])
            return out
    return U


def flatten_alts(v):
    if isinstance(v, list):
        out = []
        for x in v:
            out.extend(flatten_alts(x))
        return out
    r = item_ref(v) if not isinstance(v, dict) else v
    return [r] if r else []
