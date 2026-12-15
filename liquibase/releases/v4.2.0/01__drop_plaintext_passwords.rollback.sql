-- The cleared plaintext passwords cannot be restored (they are not kept anywhere), and a
-- validated constraint accepts every row a NOT VALID one would: nothing to undo.
SELECT 1;
