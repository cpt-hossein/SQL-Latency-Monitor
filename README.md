# SQL Latency Monitor

سنسور PRTG برای اندازه‌گیری تاخیر یک دیتابیس Microsoft SQL Server، بدون نصب هیچ ماژولی روی سرور مانیتورینگ.

سنسورهای آماده PRTG برای این کار مناسب نیستند: `Microsoft SQL v2` مقدار خروجی کوئری را نشان می‌دهد، نه میلی‌ثانیه را. پس یک سنسور `EXE/Script Advanced` می‌سازیم که خودش زمان را اندازه می‌گیرد و به‌صورت XML برمی‌گرداند.

## چه چیزی اندازه‌گیری می‌شود

| کانال | معنی | نوع |
| --- | --- | --- |
| `Query latency` | میانه زمان round-trip یک `SELECT 1` روی کانکشن باز (کانال اصلی، تعیین‌کننده وضعیت سنسور) | میلی‌ثانیه |
| `Login latency` | زمان باز کردن کانکشن تازه: اتصال TCP + احراز هویت | میلی‌ثانیه |
| `Active sessions` | تعداد session کاربران (اختیاری، با `-IncludeServerStats`) | تعداد |
| `Blocked requests` | تعداد درخواست‌های blocked (اختیاری، با `-IncludeServerStats`) | تعداد |

اگر اتصال برقرار نشود، سنسور `Down` می‌شود و علت در پیام سنسور می‌آید.

هر دو عدد از دید سرور PRTG/Probe اندازه‌گیری می‌شوند، پس تاخیر شبکه هم داخلشان است. برای تفکیک، یک سنسور `Ping` هم روی همان Device بگذارید: اگر Ping سالم و `Login latency` بالا باشد، مشکل در SQL یا احراز هویت است، نه شبکه.

## ۱. ساخت اکانت فقط‌خواندنی روی SQL Server

فایل [`sql/grant-permissions.sql`](sql/grant-permissions.sql) را در `master` اجرا کنید و رمز آن را عوض کنید:

```sql
CREATE LOGIN [prtg_monitor] WITH PASSWORD = N'...', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;
GRANT CONNECT SQL TO [prtg_monitor];
GRANT VIEW SERVER STATE TO [prtg_monitor];   -- فقط برای کانال‌های اختیاری آماری
```

آماده‌سازی سمت SQL:

- حالت احراز هویت Mixed Mode و پروتکل TCP/IP فعال باشد (`SQL Server Configuration Manager` → `SQL Server Network Configuration` → `Protocols`).
- اگر Instance پیش‌فرض نیست، پورت واقعی آن را در `-Port` بدهید.
- اگر فقط Windows Authentication دارید: این فایل SQL را اجرا نکنید، سنسور را بدون `-User` بسازید و اکانت سرویس PRTG (مثلاً `NT AUTHORITY\SYSTEM` یا `DOMAIN\svc_prtg$`) را با `CREATE LOGIN [...] FROM WINDOWS` و `GRANT CONNECT SQL` مجاز کنید.

## ۲. انتقال اسکریپت روی سرور Probe

`SqlLatencyProbe.ps1` را در این پوشه روی همان ماشینی کپی کنید که سنسور اجرا می‌شود (Core یا Remote Probe؛ در کلاستر روی همه نودها):

```
C:\Program Files (x86)\PRTG Network Monitor\Custom Sensors\EXEXML\SqlLatencyProbe.ps1
```

الزامات: Windows PowerShell 5.1 (کلاس `System.Data.SqlClient` از .NET Framework می‌آید، نیازی به نصب درایور یا ماژول نیست) و .NET Framework 4.7.2 روی سیستم Probe که خود PRTG هم لازم دارد.

Execution Policy را برای اسکریپت‌های امضانشده بررسی کنید؛ در صورت نیاز فایل را امضا کنید یا:

```powershell
Set-ExecutionPolicy -Scope LocalMachine RemoteSigned
```

## ۳. ساخت فایل رمز (رمز در اسکریپت و در پارامتر سنسور نمی‌آید)

فایل رمز باید با همان اکانتی ساخته شود که PRTG با آن اسکریپت را اجرا می‌کند (به‌طور پیش‌فرض `Local System`). برای اجرا در همان اکانت با [`PsExec` از Sysinternals](https://learn.microsoft.com/sysinternals/downloads/psexec):

```powershell
psexec -i -s powershell.exe
```

و سپس در آن پنجره:

```powershell
New-Item -ItemType Directory -Force 'C:\ProgramData\PRTG-SqlLatency' | Out-Null
Read-Host -AsSecureString 'SQL password' |
    ConvertFrom-SecureString |
    Set-Content 'C:\ProgramData\PRTG-SqlLatency\sql-credential.secure'
icacls 'C:\ProgramData\PRTG-SqlLatency' /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F'
```

فایل با DPAPI برای همان اکانت رمز می‌شود؛ اگر بعداً اکانت سرویس PRTG را عوض کردید، فایل را دوباره بسازید.

## ۴. تست دستی قبل از ساخت سنسور

روی Probe، در همان اکانت سرویس:

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Program Files (x86)\PRTG Network Monitor\Custom Sensors\EXEXML\SqlLatencyProbe.ps1" -Server sql01 -Database master -User prtg_monitor -IncludeServerStats
```

باید یک XML مثل این ببینید (اگر اتصال برقرار نشود، `error` می‌آید):

```xml
<prtg>
  <result>
    <channel>Query latency</channel>
    <value>3.4</value>
    <unit>TimeResponse</unit>
    ...
```

## ۵. ساخت سنسور در PRTG

1. Device را همان سرور SQL بسازید (تا `%host` درست به آن اشاره کند).
2. `Add Sensor` → `EXE/Script Advanced` → اسکریپت `SqlLatencyProbe.ps1`.
3. فیلد `Parameters`:

   ```
   -Server %host -Database master -User prtg_monitor -IncludeServerStats
   ```

   اگر سنسور روی Device دیگری ساخته می‌شود، به‌جای `%host` آدرس یا نام سرور SQL را بنویسید.
4. بازه: `60` ثانیه. `Timeout` سنسور را بالاتر از زمان اجرای اسکریپت بگذارید (پیش‌فرض ۶۰ ثانیه کافی است).
5. `Test` بزنید و بعد Save.

### آستانه‌ها

مقدارهای پیش‌فرض داخل اسکریپت: کوئری ۱۰۰ms هشدار / ۵۰۰ms خطا، لاگین ۵۰ms هشدار / ۲۰۰ms خطا. اینها فقط اولین بار روی کانال نوشته می‌شوند؛ بعد از ۱–۲ روز baseline، در `Channel Settings` هر کانال مقدار واقعی خودتان را بگذارید. برای تغییر پیش‌فرض هنگام ساخت سنسور، همین پارامترها را به `Parameters` اضافه کنید:

```
-WarnQueryMs 20 -ErrorQueryMs 80 -WarnLoginMs 30 -ErrorLoginMs 120
```

### پارامترهای پشتیبانی‌شده

| پارامتر | پیش‌فرض | کاربرد |
| --- | --- | --- |
| `-Server` | اجباری | نام یا IP سرور SQL |
| `-Port` | `1433` | پورت Instance |
| `-Database` | `master` | دیتابیس اتصال؛ هیچ جدولی خوانده نمی‌شود |
| `-User` | – | لاگین SQL؛ بدون آن Windows Auth |
| `-PasswordFile` | `C:\ProgramData\PRTG-SqlLatency\sql-credential.secure` | فایل رمز DPAPI |
| `-TimeoutSeconds` | `10` | تایم‌اوت اتصال و کوئری |
| `-Rounds` | `3` | تعداد نمونه؛ میانه گزارش می‌شود |
| `-Encrypt` | خاموش | اتصال رمزنگاری‌شده (گواهی self-signed پذیرفته می‌شود) |
| `-IncludeServerStats` | خاموش | کانال‌های Active sessions و Blocked requests |

## عیب‌یابی

- **سنسور Down با `Cannot connect …`**: اتصال TCP، Mixed Mode یا رمز. از خود Probe با `Test-NetConnection sql01 -Port 1433` و `sqlcmd -S tcp:sql01,1433 -U prtg_monitor -P ...` بررسی کنید.
- **`Login failed for user` با زمان اجرای کوتاه**: رمز اشتباه یا اکانت قفل/غیرفعال؛ فایل رمز را دوباره بسازید.
- **پیام `server stats unavailable`**: `VIEW SERVER STATE` داده نشده؛ یا آن را بدهید یا `-IncludeServerStats` را بردارید.
- **خطای XML یا خروجی خالی**: اجرای دستی مرحله ۴ را ببینید؛ PRTG فقط XML معتبر را می‌پذیرد. اگر PowerShell Security Enhancement فعال است، اسکریپت نباید از `Write-Host` استفاده کند (این اسکریپت فقط `Write-Output` دارد).
- **`Cannot read the credential file`**: فایل با اکانت دیگری ساخته شده یا اکانت سرویس PRTG عوض شده؛ مرحله ۳ را در اکانت سرویس تکرار کنید.
- **`Login latency` نرمال ولی `Query latency` بالا**: احتمالاً انتظار on lock/resource، کوئری‌های سنگین یا CPU/RAM سرور؛ کانال‌های Active sessions و Blocked requests را ببینید و `sys.dm_exec_requests` را روی خود سرور چک کنید.
