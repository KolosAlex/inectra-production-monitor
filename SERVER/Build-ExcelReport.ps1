param(
    [Parameter(Mandatory)][string]$ReportsRoot,
    [Parameter(Mandatory)][string]$OutputPath,
    [switch]$Open
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Release-ComObject {
    param([object]$Object)
    if ($null -ne $Object -and [Runtime.InteropServices.Marshal]::IsComObject($Object)) {
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Object)
    }
}

function Convert-CellValue {
    param([string]$Header, [object]$Value)
    $text = [string]$Value
    if (-not $text) { return $null }
    if ($Header -in @('Дата','Date')) {
        $date = [datetime]::MinValue
        if ([datetime]::TryParseExact($text, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)) { return $date }
    }
    if ($Header -match '(?i)(число\)|,\s*(шт|мм|м2|м3)$|^Шпинделей$|^Партии$|^Изделия, шт$|^Подпрограмм|^Запусков|шт/ч$)') {
        $number = 0.0
        if ([double]::TryParse($text, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::GetCultureInfo('ru-RU'), [ref]$number)) { return $number }
    }
    return $text
}

function Add-ReportSheet {
    param(
        [object]$Workbook,
        [string]$Name,
        [string]$CsvPath,
        [string[]]$Columns = @()
    )
    $sheet = $Workbook.Worksheets.Add()
    $sheet.Name = $Name
    $rows = @(Import-Csv -LiteralPath $CsvPath -Delimiter ';' -Encoding UTF8)
    if ($rows.Count -eq 0) {
        $sheet.Cells.Item(1,1).Value2 = 'Нет данных'
        return ,$sheet
    }
    if ($Columns.Count -eq 0) { $Columns = @($rows[0].PSObject.Properties.Name) }

    $matrix = New-Object 'object[,]' ($rows.Count + 1), $Columns.Count
    for ($column = 0; $column -lt $Columns.Count; $column++) { $matrix[0,$column] = $Columns[$column] }
    for ($row = 0; $row -lt $rows.Count; $row++) {
        $targetRow = $row + 1
        for ($column = 0; $column -lt $Columns.Count; $column++) {
            $property = $rows[$row].PSObject.Properties[$Columns[$column]]
            $matrix[$targetRow,$column] = if ($null -eq $property) { $null } else { Convert-CellValue $Columns[$column] $property.Value }
        }
    }

    $range = $sheet.Range($sheet.Cells.Item(1,1), $sheet.Cells.Item($rows.Count + 1,$Columns.Count))
    $range.Value2 = $matrix
    $header = $sheet.Range($sheet.Cells.Item(1,1), $sheet.Cells.Item(1,$Columns.Count))
    $header.Font.Bold = $true
    $header.Font.Color = 0xFFFFFF
    $header.Interior.Color = 0x6B5B18
    $header.HorizontalAlignment = -4108
    $header.VerticalAlignment = -4108
    $header.WrapText = $true
    $header.RowHeight = 34
    $range.Font.Name = 'Aptos'
    $range.Font.Size = 10
    $range.VerticalAlignment = -4160
    [void]$range.AutoFilter()
    $sheet.Application.ActiveWindow.SplitRow = 1
    $sheet.Application.ActiveWindow.FreezePanes = $true
    $sheet.Application.ActiveWindow.DisplayGridlines = $false

    for ($column = 1; $column -le $Columns.Count; $column++) {
        $columnRange = $sheet.Columns.Item($column)
        [void]$columnRange.AutoFit()
        if ($columnRange.ColumnWidth -gt 42) { $columnRange.ColumnWidth = 42 }
        if ($columnRange.ColumnWidth -lt 10) { $columnRange.ColumnWidth = 10 }
        $title = $Columns[$column - 1]
        $dataColumnRange = $sheet.Range($sheet.Cells.Item(2,$column), $sheet.Cells.Item($rows.Count + 1,$column))
        if ($title -in @('Дата','Date')) {
            $dataColumnRange.NumberFormatLocal = 'дд.мм.гггг'
            if ($columnRange.ColumnWidth -lt 14) { $columnRange.ColumnWidth = 14 }
        }
        elseif ($title -match '(?i)ч \(число\)') { $dataColumnRange.NumberFormatLocal = '0,000' }
        elseif ($title -match '(?i)м3$') { $dataColumnRange.NumberFormatLocal = '0,00000' }
        elseif ($title -match '(?i)(,\s*мм$|м2$|шт/ч$)') { $dataColumnRange.NumberFormatLocal = '0,000' }
        if ($title -match '^Работа$|^Отработано$|^Общее время изготовления$') { $columnRange.Interior.Color = 0xD9EAD3 }
        elseif ($title -match '^Простой$|^Простой всего$|Пауза') { $columnRange.Interior.Color = 0xFFF2CC }
        elseif ($title -match 'Ожидание') { $columnRange.Interior.Color = 0xE7E6E6 }
        elseif ($title -match 'Авария') { $columnRange.Interior.Color = 0xF4CCCC }
    }
    $range.Borders.Item(9).Color = 0xD9D9D9
    $range.Borders.Item(9).LineStyle = 1
    $sheet.Rows.Item(1).AutoFilter()
    $sheet.Activate()
    $sheet.Range('A2').Select() | Out-Null
    return ,$sheet
}

$excel = $null
$workbook = $null
$temporaryPath = Join-Path ([IO.Path]::GetDirectoryName($OutputPath)) ('.' + [IO.Path]::GetFileNameWithoutExtension($OutputPath) + '.' + $PID + '.xlsx')
try {
    New-Item -ItemType Directory -Path ([IO.Path]::GetDirectoryName($OutputPath)) -Force | Out-Null
    $excel = New-Object -ComObject Excel.Application
    $excel.Visible = $false
    $excel.DisplayAlerts = $false
    $excel.ScreenUpdating = $false
    $workbook = $excel.Workbooks.Add()
    while ($workbook.Worksheets.Count -gt 1) { $workbook.Worksheets.Item($workbook.Worksheets.Count).Delete() }
    $blankSheet = $workbook.Worksheets.Item(1)

    [void](Add-ReportSheet $workbook 'Краткий отчёт' (Join-Path $ReportsRoot 'Краткий_отчёт.csv'))
    [void](Add-ReportSheet $workbook 'Сводка по дням' (Join-Path $ReportsRoot 'Сводка_по_дням.csv'))
    [void](Add-ReportSheet $workbook 'За месяц' (Join-Path $ReportsRoot 'Сводка_за_месяц.csv'))
    [void](Add-ReportSheet $workbook 'Изделия' (Join-Path $ReportsRoot 'Статистика_по_изделиям.csv'))
    [void](Add-ReportSheet $workbook 'Итоги УП' (Join-Path $ReportsRoot 'Итоги_УП_по_изделиям.csv'))
    $downtimeColumns = @('Дата','День недели','Станок','Работа','Простой всего','Пауза (жёлтая)','Ожидание (белая)','Авария (красная)','Инектра выключена','Нет сигнала','Работа, ч (число)','Простой, ч (число)','Пауза, ч (число)','Ожидание, ч (число)','Авария, ч (число)')
    [void](Add-ReportSheet $workbook 'Простои' (Join-Path $ReportsRoot 'Простои_станков.csv') $downtimeColumns)

    $method = $workbook.Worksheets.Add()
    $method.Name = 'Методика'
    $methodData = @(
        @('ИНЕКТРА — методика расчёта',''),
        @('Краткий отчёт','Дата, станок, изделие, общее время изготовления, простой и количество без детализации по УП.'),
        @('Сводка по дням','Отработанное время, простой, количество, метраж и объём по каждому изделию за день.'),
        @('За месяц','Сумма отработанного времени, простоя, количества, метража и объёма за календарный месяц.'),
        @('Итоги УП','Одна строка на изделие за день: все связанные УП и подпрограммы суммируются без детализации операций и статуса сигнала.'),
        @('Работа','Только зелёная кнопка «Работа»; состояние RUN подтверждено интерфейсом Инектры.'),
        @('Пауза','Жёлтая кнопка HOLD/PAUSE.'),
        @('Ожидание','Белое состояние READY/IDLE/STOP — подтверждённый простой.'),
        @('Авария','Красное состояние ALARM.'),
        @('Простой всего','Пауза + ожидание + авария + время, когда Инектра выключена. Нет сигнала сюда не входит.'),
        @('Количество изделий','Определяется по блокам первого прохода черновой УП; явное «N шт» в имени черновой УП имеет приоритет, затем «N шт» в имени папки проекта.'),
        @('Габарит изделия','Медианный габарит повторяющихся блоков первого слоя с учётом диаметра фрезы.'),
        @('Высота изделия','Разница между верхом заготовки из Material Size и минимальным рабочим Z.'),
        @('Связь операций','Все УП одной проектной папки наследуют количество и геометрию черновой: чистовая, доработка, шканты, переворот, V90, петли, фасонка.'),
        @('Выпуск','Количество готовых изделий начисляется после завершения последней производственной операции проекта — обычно фасонки или обрезки. Геометрия и количество наследуются от черновой УП.'),
        @('Единицы времени','Меньше часа показано в минутах; от часа — в часах. Числовые колонки оставлены для формул и сводных таблиц.'),
        @('Обновлено',(Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
    )
    $methodMatrix = New-Object 'object[,]' $methodData.Count, 2
    for($r=0;$r -lt $methodData.Count;$r++){ $methodMatrix[$r,0]=$methodData[$r][0]; $methodMatrix[$r,1]=$methodData[$r][1] }
    $method.Range('A1:B' + $methodData.Count).Value2 = $methodMatrix
    $method.Range('A1:B1').Merge()
    $method.Range('A1').Font.Bold = $true
    $method.Range('A1').Font.Size = 16
    $method.Range('A1').Font.Color = 0xFFFFFF
    $method.Range('A1:B1').Interior.Color = 0x6B5B18
    $method.Columns.Item(1).ColumnWidth = 25
    $method.Columns.Item(2).ColumnWidth = 95
    $method.Range('A1:B' + $methodData.Count).WrapText = $true
    $method.Range('A1:B' + $methodData.Count).VerticalAlignment = -4160
    $method.Rows.AutoFit() | Out-Null
    $method.Application.ActiveWindow.DisplayGridlines = $false

    foreach ($sheetName in @('Методика','Простои','Итоги УП','Изделия','За месяц','Сводка по дням','Краткий отчёт')) {
        $workbook.Worksheets.Item($sheetName).Move($workbook.Worksheets.Item(1))
    }
    $blankSheet.Delete()
    Release-ComObject $blankSheet
    $blankSheet = $null
    $workbook.Worksheets.Item('Итоги УП').Activate()
    Release-ComObject $method
    $method = $null
    $workbook.SaveAs($temporaryPath, 51)
    $workbook.Close($false)
    Release-ComObject $workbook
    $workbook = $null
    $excel.Quit()
    Release-ComObject $excel
    $excel = $null
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()

    $temporaryReady = $false
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        try {
            $stream = New-Object IO.FileStream($temporaryPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            $stream.Dispose()
            $temporaryReady = $true
            break
        }
        catch { Start-Sleep -Milliseconds 100 }
    }
    if (-not $temporaryReady) { throw ('Excel не освободил временный файл отчёта: ' + $temporaryPath) }
    Copy-Item -LiteralPath $temporaryPath -Destination $OutputPath -Force
    Remove-Item -LiteralPath $temporaryPath -Force
}
finally {
    if ($null -ne $workbook) { try { $workbook.Close($false) } catch {}; Release-ComObject $workbook }
    if ($null -ne $excel) { try { $excel.Quit() } catch {}; Release-ComObject $excel }
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue }
}

if ($Open) { Start-Process -FilePath $OutputPath }
Write-Output $OutputPath
