-- conditions go through projections, sorting and grouping keys
select k, n from (select a as k, count(*) as n from t group by a) q where k = 1 and n > 2
-- a condition above drops the rows without a partner
select t.a from t left join u on t.a = u.a where u.d > date '2020-01-01'
-- full becomes left
select u.d from t full join u on t.a = u.a where t.b = 'x'
-- IS NULL keeps them
select t.a from t left join u on t.a = u.a where u.a is null
-- one side of ON goes down
select t.a from t left join u on t.a = u.a and u.a < 5 and t.a > 1
-- into both sides of a union
select a from (select a, b from t union all select a, 'u' from u) q where b = 'u'
-- a window keeps the conditions that are not about whole partitions
select * from (select a, b, row_number() over (partition by a order by b) r from t) q where a = 1 and b = 'x'
-- what may fail stays
select n from (select 10 // a as n, b from t) q where n > 1 and b = 'x'
-- unused aggregates and windows
select a from (select a, sum(c) s from t group by a) q
select a from (select a, rank() over (order by c) r from t) q
-- at most one partner, and nobody reads it
select t.b from t left join (select a, max(d) m from u group by a) q on q.a = t.a
-- maybe more than one
select t.b from t left join u on u.a = t.a
-- constants
select a + (2 * 3) from t where 1 = 1 and (b = 'x' or 1 = 2) and upper('y') = 'Y'
select a from t where a > 1 and 1 = 2
-- it fails when a row needs it
select 1 // 0 from t
-- WITH that is read once, and twice
with w as (select a, b from t) select a from w where b = 'x'
with w as (select a, b from t) select x.a from w x join w y on x.a = y.a where x.b = 'x'
-- the same expression twice
select upper(b) || 'x', upper(b) || 'y' from t
select sum(c * 2), sum(c * 2 + 1) from t
-- not computed for every row, so not by itself
select case when a > 1 then upper(b) end, case when a < 1 then upper(b) end from t
-- a key that may fail stays one, as all rows were asked before
select t.b from t join u on t.a * 3 = u.a * 3 and t.a < u.a
select t.b from t, u where t.a + 1 = u.a + 1
-- but not if fewer rows would be asked
select t.b from t, u where t.a < u.a and t.a + 1 = u.a + 1
-- LIKE cannot fail, but its ESCAPE can
select t.a from t join u on t.a = u.a where t.b like '%x%' and t.b not ilike 'y%'
select t.a from t join u on t.a = u.a where t.b like '%x%' escape '!'
-- a search in text after what costs less, and before what can fail
select a from t where b like '%x%' and cast(b as int) > 1 and b <> '' and a > 1
-- each side of an OR over two tables gets its part of it
select t.a from t join u on t.a = u.a where (t.b = 'x' and u.d > date '2020-01-01') or (t.b = 'y' and u.a < 5)
-- unless a branch says nothing about it
select t.a from t join u on t.a = u.a where (t.b = 'x' and u.d > date '2020-01-01') or t.b = 'y'
-- UNNEST and LATERAL: without a join where the right side makes rows of nothing else
select a, x from t, unnest([a, 2]) u(x) where x > 1 and a > 5
select t.a, n from t, lateral (select count(*) as n from u where u.a = t.a) c where t.a > 5
select [x + a for x in [1, 2] if x > a] from t
