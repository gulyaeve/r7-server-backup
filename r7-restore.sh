#!/bin/bash

# Проверка что запускается от root
if [ $(id -u) -ne 0 ] &>/dev/null; then
  echo "Запустите от root"
  exit 1
fi

# Путь до файла конфигурации
source /usr/local/etc/backup.conf
 
# Функция для обработки прерываний
trap cleanup INT TERM
trap cleanup_exit EXIT

options=$(ls -1 /srv/backup/corpportal/cddisk_db_*.tar.gz)
echo "Выберите файл базы данных для восстановления:"
select option in $options; do
  DB_FILE=$option
  break
done


# Функции для логирования
log_info() {
    echo "$(date +'%Y-%m-%d %H:%M:%S') INFO: $1" | tee -a "$LOG_FILE"
}
 
log_warn() {
    echo "$(date +'%Y-%m-%d %H:%M:%S') WARN: $1" | tee -a "$LOG_FILE"
}
 
log_error() {
    echo "$(date +'%Y-%m-%d %H:%M:%S') ERROR: $1" | tee -a "$LOG_FILE"
}
 
# Функция очистки при прерывании
cleanup() {
    log_info "Скрипт восстановления прерван. Выполняется очистка..."
    # Добавьте дополнительные шаги очистки, если необходимо
    exit 1
}
 
# Функция очистки при выходе
cleanup_exit() {
    log_info "Скрипт восстановления завершает работу."
    # Добавьте дополнительные шаги очистки, если необходимо
    exit 1
}

rsync_msg(){
  code_err=$1
  host_ip=$2
  # Проверяем код возврата
  if [ $code_err -eq 23 ]; then
    log_error "Ошибка: rsync не установлен или произошла другая фатальная ошибка на удаленном хосте $host_ip. (code 23).  Проверьте установку rsync или настройки сети."
    exit 1
  elif [ $code_err -ne 0 ]; then
    log_error "Ошибка rsync (code $code_err) при копировании с $host_ip. Смотрите лог: $LOG_FILE"
    exit 1
  fi

  log_info "Копирование с $host_ip завершено успешно."
}

# Проверка наличия необходимых команд
if ! command -v lbzip2 &> /dev/null; then
    log_error "Ошибка: lbzip2 не установлен. Установите lbzip2 и повторите попытку."
    exit 1
fi
 
if ! command -v rsync &> /dev/null; then
    log_error "Ошибка: rsync не установлен. Установите rsync и повторите попытку."
    exit 1
fi
 
if ! command -v psql &> /dev/null; then
    log_error "Ошибка: psql не установлен. Установите psql и повторите попытку."
    exit 1
fi
 
# Функция для получения пути до директории supervisor
get_supervisor_dir() {
    local server=\$1
    local supervisor_dir=""
 
    if ssh -i "$SSH_KEY_PATH" -p "$SSH_PORT" root@"$server" "test -d /etc/supervisord.d" 2>/dev/null; then
        supervisor_dir="/etc/supervisord.d"
    elif ssh -i "$SSH_KEY_PATH" -p "$SSH_PORT" root@"$server" "test -d /etc/supervisor" 2>/dev/null; then
        supervisor_dir="/etc/supervisor"
    else
        log_error "Не найден каталог supervisor на сервере $server"
        return 1
    fi
 
    echo "$supervisor_dir"
    return 0
}
 
# Функция для восстановления баз данных
restore_databases() {
    # Копируем файл конфигурации appsettings.json из резервной копии
    cp "$BACKUP_DIR/ks/opt/r7-office/Api/appsettings.json" .
    # Или с хоста
    # scp -i "$SSH_KEY_PATH" -P "$SSH_PORT" root@"$KS_IP":/opt/r7-office/Api/appsettings.json .
    SCP_EXIT_STATUS=$?
 
    if [ $SCP_EXIT_STATUS -eq 0 ]; then
        log_info "Файл конфигурации успешно скопирован."
    else
        log_error "Не удалось скопировать файл конфигурации."
        exit 1
    fi
 
    # Извлекаем параметры для подключения к PostgreSQL
    DB_PATH_PARAM=./appsettings.json
    PSQL_HOST=$(grep -oP "Host=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2)
    PSQL_DB_NAME=$(grep -oP "Database=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2)
    PSQL_USER=$(grep -oP "Username=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2)
    PSQL_PASS=$(grep -oP "Password=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2)
    PSQL_PORT=$(grep -oP "Port=[^\";]*" $DB_PATH_PARAM | head -1 | cut -d'=' -f2)
 
    export PGPASSWORD=$PSQL_PASS
    PSQL="psql -h $PSQL_HOST -p $PSQL_PORT -U $PSQL_USER -d postgres"
 
    # Проверяем существование базы данных
    DATABASE_EXISTS=$($PSQL -tc "SELECT 1 FROM pg_database WHERE datname = '$PSQL_DB_NAME';")
 
    if [ -z "$DATABASE_EXISTS" ]; then
        # База данных не существует, создаем её
        log_info "База данных $PSQL_DB_NAME не существует. Создание новой базы данных."
        $PSQL -c "CREATE DATABASE $PSQL_DB_NAME;"
        if [ $? -eq 0 ]; then
            log_info "База данных $PSQL_DB_NAME успешно создана."
        else
            log_error "Не удалось создать базу данных $PSQL_DB_NAME."
            exit 1
        fi
    else
        # База данных существует, удаляем её перед восстановлением
        log_info "База данных $PSQL_DB_NAME существует. Удаление существующей базы данных."
        $PSQL -c "DROP DATABASE IF EXISTS $PSQL_DB_NAME;"
        if [ $? -eq 0 ]; then
            log_info "Существующая база данных $PSQL_DB_NAME успешно удалена."
        else
            log_error "Не удалось удалить существующую базу данных $PSQL_DB_NAME."
            exit 1
        fi
 
        # Создаем новую базу данных
        $PSQL -c "CREATE DATABASE $PSQL_DB_NAME;"
        if [ $? -eq 0 ]; then
            log_info "Новая база данных $PSQL_DB_NAME успешно создана."
        else
            log_error "Не удалось создать новую базу данных $PSQL_DB_NAME."
            exit 1
        fi
    fi
 
    # Восстанавливаем базу данных из резервной копии
    pg_restore -h $PSQL_HOST -p $PSQL_PORT -U $PSQL_USER -d $PSQL_DB_NAME -v "$DB_FILE"
    if [ $? -eq 0 ]; then
        log_info "База данных $PSQL_DB_NAME успешно восстановлена."
    else
        log_error "Не удалось восстановить базу данных $PSQL_DB_NAME."
        exit 1
    fi
 
    # Удаляем файл конфигурации
    rm -f $DB_PATH_PARAM
}
 
# Начало процесса восстановления
START_RESTORE_TIME=$(date +'%Y-%m-%d %H:%M:%S')
log_info "Начало процесса восстановления: $START_RESTORE_TIME"
 
# Восстановление баз данных
restore_databases
 
# Восстановление данных с помощью rsync
log_info "Начало восстановления данных с резервной копии на серверы."
 
# Восстановление данных на сервер DS
log_info "Восстановление /etc/r7-office на $DS_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/ds/etc/r7-office/ root@$DS_IP:/etc/r7-office/
rsync_msg $? $DS_IP
 
log_info "Восстановление /var/www/r7-office на $DS_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/ds/var/www/r7-office/ root@$DS_IP:/var/www/r7-office/
rsync_msg $? $DS_IP
 
# Восстановление данных на сервер KS
log_info "Восстановление директории supervisor на $KS_IP"
KS_SUPERVISOR_DIR=$(get_supervisor_dir $KS_IP)
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/ks/$KS_SUPERVISOR_DIR/ root@$KS_IP:$KS_SUPERVISOR_DIR/
rsync_msg $? $KS_IP
 
log_info "Восстановление /opt/r7-office на $KS_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/ks/opt/r7-office/ root@$KS_IP:/opt/r7-office/
rsync_msg $? $KS_IP
 
log_info "Восстановление /var/r7-office на $KS_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/ks/var/r7-office/ root@$KS_IP:/var/r7-office/
rsync_msg $? $KS_IP
 
log_info "Восстановление /var/www/r7-office на $KS_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/ks/var/www/r7-office/ root@$KS_IP:/var/www/r7-office/
rsync_msg $? $KS_IP
 
# Восстановление данных на сервер SRCH
log_info "Восстановление директории supervisor на $SRCH_IP"
SRCH_SUPERVISOR_DIR=$(get_supervisor_dir $SRCH_IP)
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/srch/$SRCH_SUPERVISOR_DIR/ root@$SRCH_IP:$SRCH_SUPERVISOR_DIR/
rsync_msg $? $SRCH_IP
 
log_info "Восстановление /opt/r7-office на $SRCH_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/srch/opt/r7-office/ root@$SRCH_IP:/opt/r7-office/
rsync_msg $? $SRCH_IP
 
log_info "Восстановление /var/r7-office на $SRCH_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/srch/var/r7-office/ root@$SRCH_IP:/var/r7-office/
rsync_msg $? $SRCH_IP
 
# Восстановление данных NFS
log_info "Восстановление данных NFS на $NFS_IP"
rsync -avz --partial -e "ssh -i $SSH_KEY_PATH -p $SSH_PORT" --log-file="$LOG_FILE" $BACKUP_DIR/nfs/mnt/ root@$NFS_IP:/mnt/
rsync_msg $? $NFS_IP
 
# Завершение процесса восстановления
END_RESTORE_TIME=$(date +'%Y-%m-%d %H:%M:%S')
log_info "Процесс восстановления завершен: $END_RESTORE_TIME"
 
# Рассчитываем общее время выполнения
START_TIMESTAMP=$(date -d "$START_RESTORE_TIME" +%s)
END_TIMESTAMP=$(date -d "$END_RESTORE_TIME" +%s)
TOTAL_DURATION=$((END_TIMESTAMP - START_TIMESTAMP))
log_info "Общее время выполнения: $TOTAL_DURATION секунд"
