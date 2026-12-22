-- Q1. Все 21 домена Кости: осталось ли что-то в базе.
WITH k(num, domain) AS (VALUES
  (642,'forum.dailyjaviee.monster'),
  (656,'video.beamysue.click'),
  (661,'demo.harddahir.cyou'),
  (682,'whm.rigidmag.com'),
  (684,'docs.buggykalen.cc'),
  (686,'www2.quiethajra.com'),
  (705,'email.microlettie.xyz'),
  (716,'host.washypache.cc'),
  (719,'email.eightbeo.cyou'),
  (729,'apps.awakeocho.top'),
  (731,'remote.oiledewu.monster'),
  (732,'dns2.innerander.one'),
  (736,'crm.lefturania.org'),
  (738,'www3.khakiguacy.xyz'),
  (740,'info.fumedhus.icu'),
  (741,'dns1.bonedduke.futbol'),
  (751,'web.fatedmohame.xyz'),
  (753,'sql.fatedmohame.xyz'),
  (760,'admin.fatedmohame.xyz'),
  (785,'new.direbirhat.xyz'),
  (792,'new.ninegifty.top')
)
SELECT k.num,
       k.domain,
       CASE WHEN d.domain_name IS NULL
            THEN 'нет записи — поддомен отозван'
            ELSE 'ЕСТЬ запись' END              AS domain_row,
       host(d.endpoint_ipv4)                    AS slot_ip,
       bd.brigade_id                            AS brigade_with_this_domain,
       bi.brigade_id                            AS brigade_on_that_slot,
       bi.main,
       host(p.control_ip)                       AS control_node
FROM k
LEFT JOIN brigades.domains_endpoints_ipv4 d ON d.domain_name   = k.domain
LEFT JOIN brigades.brigades              bd ON bd.domain_name  = k.domain
LEFT JOIN brigades.brigades              bi ON bi.endpoint_ipv4 = d.endpoint_ipv4
LEFT JOIN pairs.pairs                     p ON p.pair_id       = bi.pair_id
ORDER BY k.num;

-- Q2. №736 crm.lefturania.org -> 23.230.52.136: единственный, кто резолвится.
SELECT b.domain_name,
       host(b.endpoint_ipv4)                    AS endpoint,
       host(p.control_ip)                       AS control_node,
       b.main,
       p.is_active                              AS pair_active,
       pei.enabled                              AS slot_enabled,
       (o.endpoint_ipv4 IS NOT NULL)            AS orphaned,
       (r.endpoint_ipv4 IS NOT NULL)            AS reserved,
       bs.active_users_count                    AS active,
       bs.total_users_count                     AS keys,
       bs.created_at::date                      AS created,
       bs.instance_created_at::date             AS instance_since,
       bs.last_seen,
       bs.update_time                           AS stats_fresh_at,
       er.latest_verdict, er.ok_days, er.blocked_days,
       er.no_listener_days, er.last_seen_on
FROM brigades.brigades b
JOIN pairs.pairs                p   ON p.pair_id        = b.pair_id
JOIN pairs.pairs_endpoints_ipv4 pei ON pei.endpoint_ipv4 = b.endpoint_ipv4
LEFT JOIN brigades.orphaned_endpoints_ipv4 o  ON o.endpoint_ipv4  = b.endpoint_ipv4
LEFT JOIN brigades.reserved_endpoints_ipv4 r  ON r.endpoint_ipv4  = b.endpoint_ipv4
LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id
                                 AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.endpoint_ipv4 = '23.230.52.136'::inet;
