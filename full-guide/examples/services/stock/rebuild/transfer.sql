-- The starting point. It moves stock and it is wrong under load. Replace it.
--
-- transfer(request_id, book, src, dst, qty) returns 'done', 'repeat' (this
-- request_id was done before; nothing moves) or 'insufficient' (nothing moves).
CREATE OR REPLACE FUNCTION rebuild.transfer(p_request int, p_book int, p_src text, p_dst text, p_qty int)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE have_src int; have_dst int;
BEGIN
  IF EXISTS (SELECT 1 FROM rebuild.transfers WHERE request_id = p_request) THEN
    RETURN 'repeat';
  END IF;
  SELECT qty INTO have_src FROM rebuild.warehouse_stock WHERE warehouse = p_src AND book = p_book;
  SELECT qty INTO have_dst FROM rebuild.warehouse_stock WHERE warehouse = p_dst AND book = p_book;
  IF have_src < p_qty THEN
    RETURN 'insufficient';
  END IF;
  UPDATE rebuild.warehouse_stock SET qty = have_src - p_qty WHERE warehouse = p_src AND book = p_book;
  UPDATE rebuild.warehouse_stock SET qty = have_dst + p_qty WHERE warehouse = p_dst AND book = p_book;
  INSERT INTO rebuild.transfers VALUES (p_request, p_book, p_src, p_dst, p_qty);
  RETURN 'done';
END $$;
