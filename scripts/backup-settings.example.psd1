# Настройки скриптов бэкапа для одного сервера.
# Скопируйте этот файл в backup-settings.psd1 рядом со скриптами и заполните.
# backup-settings.psd1 содержит токен Telegram: не добавляйте его в git,
# доступ на чтение - только учётной записи, от которой запускаются задания.
@{
    # Имя сервера для сообщений и экземпляр SQL Server
    ServerName  = 'MSSQL2'
    SqlInstance = 'MSSQL2\MSSQLSERVER'

    # Доверять сертификату SQL Server при подключении (DBATools 2.x по умолчанию проверяет его).
    # Нужно, если сертификат самоподписанный или выдан ЦС, которому компьютер не доверяет.
    TrustServerCertificate = $true

    # Корневой каталог бэкапов: бэкапы базы лежат в <BackupRoot>\<база>
    BackupRoot  = '\\veeamsrv.kcep.local\backup$\mssql'

    # Суффикс каталога для master и msdb: <BackupRoot>\master-mssql, <BackupRoot>\msdb-mssql
    SystemDirSuffix = '-mssql'

    # Имя, переданное в -Db -> настоящее имя базы
    DbAliases = @{
        'docflow_corp' = 'docflow_corp_new'
    }

    # Лог скриптов
    LogFile = 'c:\scripts\PS\1c-backup.log'

    # Telegram. Токен можно не писать сюда, а задать переменной окружения BACKUP_TELEGRAM_TOKEN.
    TelegramToken  = ''
    TelegramChatId = 0

    # Сколько хранить бэкапы. Проверяется по порядку, первое совпадение (шаблон -like) побеждает.
    #   Days          - все бэкапы (полные, дифференциальные, журналы): восстановление на любой момент
    #   MonthlyMonths - сверх того хранить полный бэкап первого воскресенья каждого месяца
    #                   за столько месяцев (восстановление на момент окончания этого бэкапа)
    # Примеры для других серверов:
    #   esb-sql: @{ Pattern = 'wms'; Days = 7; MonthlyMonths = 12 }
    #   nsql:    @{ Pattern = '*';   Days = 7; MonthlyMonths = 15 }   (после правил для master* и msdb*)
    Retention = @(
        @{ Pattern = 'enterprise'; Days = 90 }
        @{ Pattern = 'msdb*';      Days = 40 }
        @{ Pattern = 'master*';    Days = 7 }
        @{ Pattern = '*';          Days = 7 }
    )

    # При разрыве цепочки (журнал не продолжает предыдущий, дифф без своего полного бэкапа)
    # сразу делать внеплановый полный бэкап. Сообщение в Telegram отправляется в любом случае.
    FullOnBrokenChain = $true

    # Сколько минут скрипт ждёт, пока закончится другой бэкап этой же базы
    LockTimeoutMinutes = 180

    # Через сколько часов отметка restore.lock считается брошенной
    RestoreLockMaxHours = 12
}
