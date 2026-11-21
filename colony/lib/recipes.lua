-- recipes.lua: the turtle recipe book (item -> {grid = {9 cells, row-major, item id
-- or false}, n = items made per craft}). Used by colony/lib/craft.lua when the ME
-- has neither the item nor a pattern for it.
--
-- EMPTY on purpose until M3b: the book is GENERATED from this pack's recipes
-- (tools/make_recipe_book.py, reading the live server's jars and KubeJS read-only),
-- never hand-typed, so it matches ATM10 8.6 exactly.
return {}
