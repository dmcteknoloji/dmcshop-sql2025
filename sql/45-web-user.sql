-- ============================================================================
-- 45-web-user.sql
-- Web uygulamasi icin en az yetkili SQL kimligi. Kurulum ve bakim (sa) ile
-- uygulama baglantisi ayrilir.
--
-- Calistirma: scripts/create-web-user.sh (sqlcmd -v DMCSHOP_WEB_PASSWORD=...)
-- Idempotent: tekrar calistirmak parolayi yeniler, izinleri ayni haliyle kurar.
--
-- Izinler (kaynak: app/src, DMCShop.Search ve DMCShop.Data):
--   shop, graph, vector semalari  SELECT   katalog, arama, fraud, oneri, VECTOR_SEARCH
--   vector.query_log              INSERT   asistan ve arama denetim kaydi
--   sunucu kapsami (login)        VIEW SERVER PERFORMANCE STATE
--                                          /olcum: sys.dm_os_sys_info (surum, CPU, bellek)
--
-- sys.dm_db_partition_stats (tablo boyutlari) icin ayri bir veritabani izni
-- gerekmiyor: gorunurluk SELECT verilen semalarla sinirli ve /olcum icin yeterli.
--
-- Sunucu kapsamli izin salt okunur bir DMV iznidir. Sunucudaki butun oturum ve
-- sorgu bilgisini gorur ama veri okumaz, ayar degistirmez. /olcum sayfasi
-- istenmiyorsa su satiri calistirarak geri alinabilir (sayfa o zaman hata verir):
--   USE master; REVOKE VIEW SERVER PERFORMANCE STATE FROM dmcshop_web;
--
-- Verilmeyenler: ops semasi, DDL, ALTER, sp_configure, UPDATE/DELETE, EXECUTE,
-- sysadmin ve diger sunucu rolleri.
-- ============================================================================

SET NOCOUNT ON;
GO

USE master;
GO

IF SUSER_ID(N'dmcshop_web') IS NULL
BEGIN
    EXEC (N'CREATE LOGIN dmcshop_web WITH PASSWORD = N''$(DMCSHOP_WEB_PASSWORD)'', DEFAULT_DATABASE = dmcshop;');
    PRINT '> dmcshop_web login olusturuldu';
END
ELSE
BEGIN
    EXEC (N'ALTER LOGIN dmcshop_web WITH PASSWORD = N''$(DMCSHOP_WEB_PASSWORD)'';');
    PRINT '> dmcshop_web login parolasi yenilendi';
END
GO

GRANT VIEW SERVER PERFORMANCE STATE TO dmcshop_web;
GO

USE dmcshop;
GO

IF USER_ID(N'dmcshop_web') IS NULL
    CREATE USER dmcshop_web FOR LOGIN dmcshop_web WITH DEFAULT_SCHEMA = shop;
GO

IF DATABASE_PRINCIPAL_ID(N'dmcshop_web_role') IS NULL
    CREATE ROLE dmcshop_web_role;
GO

IF IS_ROLEMEMBER(N'dmcshop_web_role', N'dmcshop_web') IS NULL OR IS_ROLEMEMBER(N'dmcshop_web_role', N'dmcshop_web') = 0
    ALTER ROLE dmcshop_web_role ADD MEMBER dmcshop_web;
GO

GRANT SELECT ON SCHEMA::shop   TO dmcshop_web_role;
GRANT SELECT ON SCHEMA::graph  TO dmcshop_web_role;
GRANT SELECT ON SCHEMA::vector TO dmcshop_web_role;
GRANT INSERT ON OBJECT::vector.query_log TO dmcshop_web_role;
GO

PRINT '> dmcshop_web_role izinleri kuruldu';
GO
