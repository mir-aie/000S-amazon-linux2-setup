#!/usr/bin/python3
# lastupdate: 2021-04-03 obata@mir-ai.co.jp

# Send host statistics (disk, mem, cpu) to miraie server

import sys
import json
import re
import subprocess
import os
import glob
import argparse
import socket
import urllib.request
import urllib.parse
import shutil
import time
import hashlib
import random

from urllib.error import URLError, HTTPError
import datetime

AWS_IMDS_TOKEN_URL = 'http://169.254.169.254/latest/api/token'
AWS_INSTANCE_ID_GET_URL = 'http://169.254.169.254/latest/meta-data/instance-id/'
LOG_FILE = '/home/ec2-user/deploy/host_status.txt'
API_HASH_SEED = 'm1ra1eAp1Dep10y'
HTTPD_ACCESS_LOGS = '/var/log/httpd/*.access.log'
# [18/Oct/2026:07:55:12 +0900] -> ('18/Oct/2026:07:55', '+0900')
ACCESS_LOG_TIME_RE = re.compile(r'\[(\d{2}/\w{3}/\d{4}:\d{2}:\d{2}):\d{2} ([+-]\d{4})\]')
OS_RELEASE_FILE = '/etc/os-release'
# PHP 8.4.29 (cli) (built: ...) -> '8.4.29'
# 起動時の警告 (PHP Warning: ...) が先に出ることがあるので、行頭が「PHP 数字」の行を探す
PHP_VERSION_RE = re.compile(r'^PHP (\d+\.\d+\.\d+\S*)', re.MULTILINE)

response = {}
instance_id = ''

proc_white_lists = [
    'php aritsan ',
    'php /var/www/production/',
    'php /var/www/staging/',
    'skyfish_',
    'python3 /home/ec2-user/',
]

CMS_AWS="/usr/bin/aws"
CMS_AWS2="/usr/local/bin/aws"

if os.path.exists(CMS_AWS2):
    CMS_AWS = CMS_AWS2

def main(argvs):
    global instance_id
    global response

    parser = argparse.ArgumentParser()
    parser.add_argument('--no-wait', action='store_true', help='APIを叩く前のランダムなsleepをしない')
    args = parser.parse_args(argvs)

    response = init_response()
    response['aws_account_id'] = get_aws_account_id()
    response['instance_id'] = get_instance_id()
    response['cpu_load']  = get_cpu_load()
    response['free_disk'] = get_free_disk()
    response['free_mem']  = get_free_mem()
    response['proc_num']  = get_proc_num()
    response['top_proc']  = get_top_proc()
    response['access_per_min']  = get_access_per_min()
    response['os_version']  = get_os_version()
    response['php_version'] = get_php_version()

    # 各サーバがAPIを叩くタイミングをずらす
    if args.no_wait:
        print ("no wait. ", response)
    else:
        sleep = 1 + random.random() * 50
        print (f"sleep {sleep} sec. ", response)
        time.sleep(sleep)

    put_host_status()

    report_exit()

def get_aws_account_id():
    cmd_results = run_cmd(f"{CMS_AWS} sts get-caller-identity".split())
    res = json.loads(cmd_results)
    if 'Account' in res:
        return res['Account']

    return ''

def get_cpu_load():
    cmd_results = run_cmd("/bin/uptime")
    for line in cmd_results.split("\n"):
        #print ("get_cpu_load", line)
        # 12:11:35 up 51 days,  4:07,  0 users,  load average: 0.00, 0.01, 0.05
        line = line.replace(',', '')
        items = line.split()
        if len(items):
            return items[-1]

    return 100

def get_free_disk():
    cmd_results = run_cmd("/bin/df -k .".split())
    for line in cmd_results.split("\n"):
        line = line.replace('%', '')
        # ファイルシス   1K-ブロック     使用   使用可 使用% マウント位置
        # /dev/nvme0n1p1    31444972 10816404 20628568   35% /
        f, b, u, a, free_disk, *m = line.split()

        if free_disk.isnumeric():
            return free_disk

    return 100

def get_free_mem():
    cmd_results = run_cmd("/bin/free".split())
    for line in cmd_results.split("\n"):
        line = line.replace('', '')
        #       total        used        free      shared  buff/cache   available
        # Mem:  3818856     2265468      958788       98832      594600     1187500
        # Swap:             0           0           0

        if 'Mem:' in line:
            typ, total, used, free, shared, buff_cache, available = line.split()
            total = int(total)
            available = int(available)
            if total > 0 and available >= 0:
                return (int)((available / total) * 100)

    return 100

def get_proc_num():
    cmd_results = run_cmd("/bin/ps -ef".split())
    line_cnt = len(cmd_results.split("\n"))

    return line_cnt - 1

def get_top_proc():
    global proc_white_lists

    # -w は1行の幅。PID〜TIME+ の列で約70文字使うので、180 だとコマンドが約110文字で切れていた。
    # 456L 側で先頭128文字を記録するので、top の上限の 512 にしてコマンドを切らずに送る
    cmd_results = run_cmd("/bin/top -c -b -n 1 -w 512".split())
    lines = cmd_results.split("\n")
    if len(lines) >= 8:
        for i in range(8, len(lines)):
            #     1 root      20   0  125452   3256   1872 S   0.0  0.1   2:53.78 /usr/lib/systemd/systemd --switched-root --syst+
            pid, user, pr, ni, virt, res, shr, s, cpu, mem, time, *command = lines[i].split()

            command_full = ' '.join(command)

            if float(cpu) >= 10:
                is_white = False
                for white in proc_white_lists:
                    if white in command_full:
                        is_white = True

                if not is_white:
                    return command_full

    return ''

def get_access_per_min():
    # 直近の確定した1分（現在が 07:56:30 なら 07:55:00〜07:55:59）
    minute_1_ago = datetime.datetime.now().astimezone().replace(second=0, microsecond=0) - datetime.timedelta(minutes=1)
    minute_20_ago = minute_1_ago - datetime.timedelta(minutes=20)

    # httpd の アクセスログの 20分前の日時形式（分まで） 18/Oct/2026:07:35
    time_20_minutes_ago_str = minute_20_ago.strftime('%d/%b/%Y:%H:%M')
    # httpd の アクセスログの 1分前の日時形式（分まで） 18/Oct/2026:07:55
    time_1_minutes_ago_str = minute_1_ago.strftime('%d/%b/%Y:%H:%M')

    # ログの時刻は多少前後するので、20分前の分より5分古い行まで読んだら打ち切る
    stop_at = minute_20_ago - datetime.timedelta(minutes=5)

    # sudo grep /var/log/httpd/*.access.log だと、ワイルドカードが一般ユーザの権限で展開されて失敗するので、root の sh で展開する
    log_files = run_cmd(['sudo', 'sh', '-c', f"ls {HTTPD_ACCESS_LOGS}"]).split()

    count_20_minutes_ago = 0
    count_minutes_ago = 0
    for log_file in log_files:
        m20, m = count_access_log(log_file, time_20_minutes_ago_str, time_1_minutes_ago_str, stop_at)
        count_20_minutes_ago += m20
        count_minutes_ago += m

    print (f"access {time_20_minutes_ago_str}={count_20_minutes_ago} {time_1_minutes_ago_str}={count_minutes_ago}")

    if (count_minutes_ago > 200):
        if count_20_minutes_ago * 3 < count_minutes_ago:
            return f"{count_minutes_ago}!"
    return count_minutes_ago

def count_access_log(log_file, time_20_minutes_ago_str, time_1_minutes_ago_str, stop_at):
    # tac でファイルの末尾から逆順に読み、20分前より古い行に達したら打ち切る（ファイル全体は読まない）
    proc = subprocess.Popen(['sudo', 'tac', log_file], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

    count_20_minutes_ago = 0
    count_minutes_ago = 0
    last_minute_str = ''
    for line in proc.stdout:
        # 1.2.3.4 - - [18/Oct/2026:07:55:12 +0900] "GET / HTTP/1.1" 200 ...
        m = ACCESS_LOG_TIME_RE.search(line.decode('utf-8', errors='replace'))
        if not m:
            continue

        minute_str = m.group(1)
        if minute_str == time_1_minutes_ago_str:
            count_minutes_ago += 1
        elif minute_str == time_20_minutes_ago_str:
            count_20_minutes_ago += 1

        # 分が変わったときだけ日時をパースして、打ち切り判定する
        if minute_str != last_minute_str:
            last_minute_str = minute_str
            line_time = datetime.datetime.strptime(f"{minute_str} {m.group(2)}", '%d/%b/%Y:%H:%M %z')
            if line_time < stop_at:
                break

    # パイプを閉じると tac は SIGPIPE で終了する
    # （sudo のプロセスは root なので、ec2-user から terminate() / kill() はできない）
    proc.stdout.close()
    proc.wait()

    return count_20_minutes_ago, count_minutes_ago

def get_os_version(os_release_file = OS_RELEASE_FILE):
    # /etc/os-release の PRETTY_NAME を返す
    #   PRETTY_NAME="Amazon Linux 2"                 -> Amazon Linux 2
    #   PRETTY_NAME="Amazon Linux 2023.12.20261219"  -> Amazon Linux 2023.12.20261219
    try:
        with open(os_release_file, encoding='utf-8') as f:
            for line in f:
                key, sep, value = line.strip().partition('=')
                if sep and key == 'PRETTY_NAME':
                    return value.strip().strip('"\'')
    except OSError as e:
        print(e, 'get_os_version : error occurred')

    return ''

def get_php_version():
    # php --version の1行目からバージョン番号を返す。PHP が入っていなければ空文字
    #   PHP 8.4.29 (cli) (built: Dec 19 2026 00:00:00) (NTS gcc x86_64) -> 8.4.29
    php = shutil.which('php') or ('/usr/bin/php' if os.path.exists('/usr/bin/php') else '')
    if not php:
        return ''

    try:
        cmd_results = run_cmd([php, '--version'])
    except OSError as e:
        print(e, 'get_php_version : error occurred')
        return ''

    return parse_php_version(cmd_results)

def parse_php_version(php_version_output):
    m = PHP_VERSION_RE.search(php_version_output)
    if m:
        return m.group(1)

    return ''

def run_cmd(cmd):
    #print ('% ' + ' '.join(cmd))
    res = subprocess.run(cmd, stdout=subprocess.PIPE)
    return res.stdout.decode('utf-8').strip()
    #sys.stdout.buffer.write(res.stdout)

def abort(msg):
    response['message'] = msg

    log_write(msg)
    exit(1)

def report_exit():
    log_write(response['message'], True)
    exit(0)

def log_write(msg, detail = False):
    my_mkdir(LOG_FILE)

    with open(LOG_FILE, mode='a') as f:
        dt_now = datetime.datetime.now()
        dt_str = dt_now.strftime('%Y/%m/%d %H:%M:%S')
        response_str = json.dumps(response)
        if (detail):
            f.write(f"{dt_str}: {msg} : {response_str}\n")
        else:
            f.write(f"{dt_str}: {msg}\n")

def my_mkdir(filename):
    dirname = os.path.dirname(filename)
    if not os.path.isdir(dirname):
        os.makedirs(dirname)

def put_host_status():
    global response

    instance_id = response['instance_id']

    api_url = f"https://deploy.pub-sec.net/api/put_host_status/{instance_id}"
    #print (f"api_url = {api_url}")

    headers = {
        "Content-Type" : "application/json"
    }
    result = http_call_post(api_url, headers, response)
    print ("put_host_status", result)
    return result

def http_call_post(url, headers = {}, payload = {}):
    #print (headers)
    #print (payload)
    request_time = int(time.time())
    original = f"{request_time}{API_HASH_SEED}".encode('utf8')
    request_hash = hashlib.sha256(original).hexdigest()

    headers = {
        "Content-Type" : "application/json"
    }
    method = 'POST'
    params = payload
    params['rt'] = request_time
    params['rh'] = request_hash
    json_data = json.dumps(params).encode("utf-8")

    # ログファイルに吐き出し
    #print ("◇SERVER_REQUEST : " + json.dumps(params))

    request = urllib.request.Request(url, method=method, headers=headers, data=json_data)

    try:
        # サーバコール
        with urllib.request.urlopen(request, timeout=8) as response:

            # サーバとの通信に成功した
            response_body = response.read().decode("utf-8")
            log_write("◇SERVER_RESPONSE : " + response_body)
            return response_body

    except HTTPError as e:
        error_desc = e.read().decode("utf-8").replace("\n", "")
        log_write ("◇ERROR_RESPONSE : " + error_desc)

        return {}


    exit(0)

def get_imds_token():
    # AL2023 は IMDSv2 必須（トークンなしの GET は 401 になる）なので、先にトークンを取得する
    request = urllib.request.Request(AWS_IMDS_TOKEN_URL, method='PUT', headers={'X-aws-ec2-metadata-token-ttl-seconds': '60'})
    try:
        with urllib.request.urlopen(request, timeout=3) as response:
            return response.read().decode("utf-8")
    except Exception as e:
        print(e, 'get_imds_token : error occurred')
        return ''

def get_instance_id():
    token = get_imds_token()
    # トークンが取れなければ IMDSv1（ヘッダーなし）で試す
    headers = {'X-aws-ec2-metadata-token': token} if token else {}
    instance_id = http_call(AWS_INSTANCE_ID_GET_URL, headers)
    #print (f"instance_id = {instance_id}")
    if not instance_id:
        abort(f"could not get instance_id")
    return instance_id

def http_call(url, headers = {}):

    request = urllib.request.Request(url, method='GET', headers=headers)

    try:
        with urllib.request.urlopen(request) as response:

            response_body = response.read().decode("utf-8")
            return response_body

    except Exception as e:
        #import traceback
        #traceback.print_exc()
        print(e, 'http_call : error occurred', url)

        # 一旦サーバにおくって、サーバからパーミッションエラーを返してもらう
        return ''

# キーがなくてもエラーで止まらないように関数を挟んでいます
def get_key(dic, key):
    if (key in dic):
        return str(dic[key])
    else:
        return str('')

def init_response():

    response = {
        'instance_id' : '',
        'cpu_load'    : '',
        'free_disk'   : '',
        'free_mem'    : '',
        'proc_num'    : '',
        'message'     : '',
        'success'     : 'Y',
    }

    return response

if __name__ == "__main__":
    main(sys.argv[1:])

