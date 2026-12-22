DECLARE @NgayChot DATE = '2026-09-15';   -- ngày chốt dữ liệu của khóa luận

/* ---------------------------------------------------------------------
   0.1. Bảng tạm #DuAn: mỗi dòng là 1 dự án, đã tính sẵn trạng thái
        đúng hạn / trễ hạn và số ngày trễ. Dùng lại cho PHẦN 2 và PHẦN 4.
   --------------------------------------------------------------------- */
DROP TABLE IF EXISTS #DuAn;
SELECT  p.Project_key,
        p.Project_name,
        p.Construction_name,
        p.Project_type,
        p.Project_status,
        p.Risk_bank,
        p.Expected_end_date,
        p.Actual_end_date,
        -- Ngày dùng để so với hạn: dự án xong lấy ngày kết thúc thực tế,
        -- dự án đang mở lấy ngày chốt dữ liệu
        CASE WHEN p.Project_status = 'Completed' THEN p.Actual_end_date
             ELSE @NgayChot END                                    AS Ngay_so_sanh,
        DATEDIFF(DAY, p.Expected_end_date,
                 CASE WHEN p.Project_status = 'Completed' THEN p.Actual_end_date
                      ELSE @NgayChot END)                          AS Delay_days,
        CASE WHEN DATEDIFF(DAY, p.Expected_end_date,
                           CASE WHEN p.Project_status = 'Completed' THEN p.Actual_end_date
                                ELSE @NgayChot END) > 0
             THEN 1 ELSE 0 END                                     AS Is_delayed
INTO    #DuAn
FROM    dbo.Dim_Project AS p;

/* ---------------------------------------------------------------------
   0.2. Bảng tạm #NhanSuThang: mỗi dòng là 1 nhân sự trong 1 tháng
        (theo tháng bắt đầu của phân công). Dùng lại cho PHẦN 3 và PHẦN 4.
   --------------------------------------------------------------------- */
DROP TABLE IF EXISTS #NhanSuThang;

SELECT  fe.Employee_key,
        e.Employee_name,
        d.[Year]                               AS Nam,
        d.MonthNumber                          AS Thang,
        SUM(fe.Workload_percent)               AS Workload_pct,      -- tổng % phân bổ trong tháng
        COUNT(*)                               AS So_phan_cong,      -- số phân công trong tháng
        COUNT(DISTINCT fe.Project_key)         AS So_du_an,          -- số dự án đồng thời
        CASE WHEN SUM(fe.Workload_percent) > 100 THEN 1 ELSE 0 END AS Is_overload
INTO    #NhanSuThang
FROM    dbo.Fact_Effort  AS fe
JOIN    dbo.Dim_Date     AS d ON d.Date_key     = fe.Start_date
JOIN    dbo.Dim_Employee AS e ON e.Employee_key = fe.Employee_key
GROUP BY fe.Employee_key, e.Employee_name, d.[Year], d.MonthNumber;


/* =====================================================================
   PHẦN 1. NHÓM HIỆU QUẢ CRM VÀ ĐẤU THẦU
   Bảng dùng: Fact_Bid, Dim_Lead, Dim_Customer, Dim_Quotation
   ===================================================================== */

/* ---------------------------------------------------------------------
   BQ 1.1. Doanh nghiệp có bao nhiêu khách hàng tiềm năng và cơ hội kinh doanh?
   KPI    : Lead Count; Opportunity Count; Opportunity Value
   Cách   : Đếm Lead trong Dim_Lead; đếm Opportunity trong Fact_Bid;
            tổng Opportunity_amount. Tách thêm cơ hội đến từ Lead và từ
            khách hàng hiện hữu.
   --------------------------------------------------------------------- */
SELECT  (SELECT COUNT(*) FROM dbo.Dim_Lead)                         AS Lead_count,
        COUNT(*)                                                    AS Opportunity_count,
        SUM(CASE WHEN b.Lead_key IS NOT NULL THEN 1 ELSE 0 END)     AS Opp_tu_Lead,
        SUM(CASE WHEN b.Lead_key IS NULL     THEN 1 ELSE 0 END)     AS Opp_tu_khach_hang,
        SUM(b.Opportunity_amount)                                   AS Opportunity_value,
        CAST(SUM(b.Opportunity_amount) / 1e9 AS DECIMAL(18,1))      AS Opportunity_value_ty_dong
FROM    dbo.Fact_Bid AS b;

/* ---------------------------------------------------------------------
   BQ 1.2. Tỷ lệ thắng thầu là bao nhiêu?
   KPI    : Win Rate; Won Opportunity Value
   Cách   : Win Rate = thắng / (thắng + thua) × 100%.
            Kèm số lượng và giá trị theo từng trạng thái (thắng, thua, đang mở).
   --------------------------------------------------------------------- */
-- 1.2a. Số lượng và giá trị theo trạng thái
SELECT  b.Opportunity_status,
        COUNT(*)                                               AS So_co_hoi,
        CAST(SUM(b.Opportunity_amount) / 1e9 AS DECIMAL(18,1)) AS Gia_tri_ty_dong
FROM    dbo.Fact_Bid AS b
GROUP BY b.Opportunity_status
ORDER BY So_co_hoi DESC;

-- 1.2b. Win Rate và giá trị cơ hội thắng
SELECT  SUM(CASE WHEN b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END) AS So_thang,
        SUM(CASE WHEN b.Opportunity_status = 'Lost'      THEN 1 ELSE 0 END) AS So_thua,
        CAST(100.0 * SUM(CASE WHEN b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END)
             / NULLIF(SUM(CASE WHEN b.Opportunity_status IN ('Converted','Lost') THEN 1 ELSE 0 END), 0)
             AS DECIMAL(6,2))                                               AS Win_rate_pct,
        CAST(SUM(CASE WHEN b.Opportunity_status = 'Converted' THEN b.Opportunity_amount ELSE 0 END) / 1e9
             AS DECIMAL(18,1))                                              AS Won_value_ty_dong
FROM    dbo.Fact_Bid AS b;

/* ---------------------------------------------------------------------
   BQ 1.3. Lead chuyển đổi qua từng giai đoạn như thế nào?
   KPI    : Lead-to-Opportunity Rate; Opportunity-to-Quotation Rate;
            Quotation-to-Win Rate; Lead-to-Win Rate
   Cách   : Phễu chỉ xét các cơ hội có nguồn từ Lead:
              Lead -> Opportunity (Lead_key NOT NULL)
                   -> có báo giá (Quotation_key NOT NULL)
                   -> thắng (Converted)
            Phần 1.3b xét toàn bộ cơ hội (cả từ khách hàng hiện hữu).
   --------------------------------------------------------------------- */
-- 1.3a. Phễu chuyển đổi từ Lead
WITH Pheu AS (
    SELECT  (SELECT COUNT(*) FROM dbo.Dim_Lead)                                      AS So_lead,
            COUNT(*)                                                                 AS So_opp_tu_lead,
            SUM(CASE WHEN b.Quotation_key IS NOT NULL THEN 1 ELSE 0 END)             AS So_opp_co_bao_gia,
            SUM(CASE WHEN b.Quotation_key IS NOT NULL
                      AND b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END)      AS So_opp_thang
    FROM    dbo.Fact_Bid AS b
    WHERE   b.Lead_key IS NOT NULL
)
SELECT  So_lead, So_opp_tu_lead, So_opp_co_bao_gia, So_opp_thang,
        CAST(100.0 * So_opp_tu_lead    / NULLIF(So_lead, 0)           AS DECIMAL(6,2)) AS Lead_to_Opp_pct,
        CAST(100.0 * So_opp_co_bao_gia / NULLIF(So_opp_tu_lead, 0)    AS DECIMAL(6,2)) AS Opp_to_Quotation_pct,
        CAST(100.0 * So_opp_thang      / NULLIF(So_opp_co_bao_gia, 0) AS DECIMAL(6,2)) AS Quotation_to_Win_pct,
        CAST(100.0 * So_opp_thang      / NULLIF(So_lead, 0)           AS DECIMAL(6,2)) AS Lead_to_Win_pct
FROM    Pheu;

-- 1.3b. Toàn bộ cơ hội: Opportunity -> báo giá -> hợp đồng (thắng)
SELECT  COUNT(*)                                                               AS So_opp,
        SUM(CASE WHEN b.Quotation_key IS NOT NULL THEN 1 ELSE 0 END)           AS So_opp_co_bao_gia,
        SUM(CASE WHEN b.Quotation_key IS NOT NULL
                  AND b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END)    AS So_bao_gia_thanh_hop_dong,
        CAST(100.0 * SUM(CASE WHEN b.Quotation_key IS NOT NULL THEN 1 ELSE 0 END)
             / NULLIF(COUNT(*), 0) AS DECIMAL(6,2))                            AS Opp_to_Quotation_pct,
        CAST(100.0 * SUM(CASE WHEN b.Quotation_key IS NOT NULL
                               AND b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END)
             / NULLIF(SUM(CASE WHEN b.Quotation_key IS NOT NULL THEN 1 ELSE 0 END), 0)
             AS DECIMAL(6,2))                                                  AS Quotation_to_Order_pct
FROM    dbo.Fact_Bid AS b;

-- 1.3c. Số cơ hội thua bị loại ngay trước khi lập báo giá
SELECT  COUNT(*)                                                         AS So_opp_thua,
        SUM(CASE WHEN b.Quotation_key IS NULL THEN 1 ELSE 0 END)         AS Thua_truoc_bao_gia,
        CAST(100.0 * SUM(CASE WHEN b.Quotation_key IS NULL THEN 1 ELSE 0 END)
             / NULLIF(COUNT(*), 0) AS DECIMAL(6,2))                      AS Ty_le_pct
FROM    dbo.Fact_Bid AS b
WHERE   b.Opportunity_status = 'Lost';

/* ---------------------------------------------------------------------
   BQ 1.4. Nguồn nào mang lại nhiều Lead và có hiệu quả chuyển đổi tốt nhất?
   KPI    : Lead Count by Source; Lead-to-Opportunity Rate by Source;
            Lead-to-Win Rate by Source
   Cách   : Gom theo Dim_Lead.UTM_source. Tính thêm Win Rate trên các cơ hội
            đã đóng của từng nguồn để thấy chất lượng cơ hội.
   --------------------------------------------------------------------- */
WITH LeadNguon AS (
    SELECT  ISNULL(l.UTM_source, N'(Không rõ nguồn)') AS Nguon,
            COUNT(*)                                  AS So_lead
    FROM    dbo.Dim_Lead AS l
    GROUP BY ISNULL(l.UTM_source, N'(Không rõ nguồn)')
),
OppNguon AS (
    SELECT  ISNULL(l.UTM_source, N'(Không rõ nguồn)')                         AS Nguon,
            COUNT(*)                                                          AS So_opp,
            SUM(CASE WHEN b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END) AS So_thang,
            SUM(CASE WHEN b.Opportunity_status = 'Lost'      THEN 1 ELSE 0 END) AS So_thua
    FROM    dbo.Fact_Bid AS b
    JOIN    dbo.Dim_Lead AS l ON l.Lead_key = b.Lead_key
    GROUP BY ISNULL(l.UTM_source, N'(Không rõ nguồn)')
)
SELECT  ln.Nguon,
        ln.So_lead,
        ISNULL(o.So_opp, 0)                                                        AS So_opp,
        ISNULL(o.So_thang, 0)                                                      AS So_thang,
        CAST(100.0 * ISNULL(o.So_opp, 0)   / NULLIF(ln.So_lead, 0) AS DECIMAL(6,2)) AS Lead_to_Opp_pct,
        CAST(100.0 * ISNULL(o.So_thang, 0) / NULLIF(ln.So_lead, 0) AS DECIMAL(6,2)) AS Lead_to_Win_pct,
        CAST(100.0 * o.So_thang / NULLIF(o.So_thang + o.So_thua, 0) AS DECIMAL(6,2)) AS Win_rate_pct
FROM    LeadNguon AS ln
LEFT JOIN OppNguon AS o ON o.Nguon = ln.Nguon
ORDER BY Lead_to_Win_pct DESC;

/* ---------------------------------------------------------------------
   BQ 1.5. Nhóm khách hàng nào có tỷ lệ thắng cao/thấp?
   KPI    : Opportunity Count by Customer Group; Opportunity Value Share;
            Win Rate by Customer Group
   Cách   : Nối Fact_Bid với Dim_Customer lấy Customer_group.
            Cột Win_rate_bo_huy_thau_pct loại các cơ hội thua vì
            "Chủ đầu tư hủy thầu" (phục vụ phần phân tích chẩn đoán 6.3.2).
   --------------------------------------------------------------------- */
SELECT  ISNULL(c.Customer_group, N'(Chưa xác định)')                                   AS Nhom_khach_hang,
        COUNT(*)                                                                        AS So_opp,
        CAST(100.0 * COUNT(*) / SUM(COUNT(*)) OVER () AS DECIMAL(6,2))                  AS Ty_trong_so_luong_pct,
        CAST(SUM(b.Opportunity_amount) / 1e9 AS DECIMAL(18,1))                          AS Gia_tri_ty_dong,
        CAST(100.0 * SUM(b.Opportunity_amount) / SUM(SUM(b.Opportunity_amount)) OVER ()
             AS DECIMAL(6,2))                                                           AS Value_share_pct,
        SUM(CASE WHEN b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END)             AS So_thang,
        SUM(CASE WHEN b.Opportunity_status = 'Lost'      THEN 1 ELSE 0 END)             AS So_thua,
        CAST(100.0 * SUM(CASE WHEN b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END)
             / NULLIF(SUM(CASE WHEN b.Opportunity_status IN ('Converted','Lost') THEN 1 ELSE 0 END), 0)
             AS DECIMAL(6,2))                                                           AS Win_rate_pct,
        CAST(100.0 * SUM(CASE WHEN b.Opportunity_status = 'Converted' THEN 1 ELSE 0 END)
             / NULLIF(SUM(CASE WHEN b.Opportunity_status = 'Converted'
                                 OR (b.Opportunity_status = 'Lost'
                                     AND ISNULL(CAST(b.Order_lost_reason AS NVARCHAR(500)), N'')
                                         NOT LIKE N'%hủy thầu%')
                               THEN 1 ELSE 0 END), 0)
             AS DECIMAL(6,2))                                                           AS Win_rate_bo_huy_thau_pct
FROM    dbo.Fact_Bid     AS b
LEFT JOIN dbo.Dim_Customer AS c ON c.Customer_key = b.Customer_key
GROUP BY ISNULL(c.Customer_group, N'(Chưa xác định)')
ORDER BY Win_rate_pct;

/* ---------------------------------------------------------------------
   BQ 1.6. Lý do thua thầu chủ yếu là gì?
   KPI    : Lost Opportunity Count by Reason; Lost Reason Share
   Cách   : Lọc cơ hội Lost, đếm theo Order_lost_reason,
            chia cho tổng số cơ hội thua.
            (CAST sang NVARCHAR vì cột nguồn kiểu TEXT, không GROUP BY được.)
   --------------------------------------------------------------------- */
SELECT  ISNULL(CAST(b.Order_lost_reason AS NVARCHAR(500)), N'(Không ghi lý do)') AS Ly_do_thua,
        COUNT(*)                                                                AS So_opp_thua,
        CAST(100.0 * COUNT(*) / SUM(COUNT(*)) OVER () AS DECIMAL(6,2))          AS Lost_reason_share_pct
FROM    dbo.Fact_Bid AS b
WHERE   b.Opportunity_status = 'Lost'
GROUP BY ISNULL(CAST(b.Order_lost_reason AS NVARCHAR(500)), N'(Không ghi lý do)')
ORDER BY So_opp_thua DESC;

-- 1.6b. Lý do thua theo nhóm khách hàng (dùng cho phát hiện về Cơ quan nhà nước)
SELECT  ISNULL(c.Customer_group, N'(Chưa xác định)')                             AS Nhom_khach_hang,
        ISNULL(CAST(b.Order_lost_reason AS NVARCHAR(500)), N'(Không ghi lý do)') AS Ly_do_thua,
        COUNT(*)                                                                 AS So_opp_thua
FROM    dbo.Fact_Bid AS b
LEFT JOIN dbo.Dim_Customer AS c ON c.Customer_key = b.Customer_key
WHERE   b.Opportunity_status = 'Lost'
GROUP BY ISNULL(c.Customer_group, N'(Chưa xác định)'),
         ISNULL(CAST(b.Order_lost_reason AS NVARCHAR(500)), N'(Không ghi lý do)')
ORDER BY Nhom_khach_hang, So_opp_thua DESC;


/* =====================================================================
   PHẦN 2. NHÓM QUẢN LÝ BÀN GIAO DỰ ÁN
   Bảng dùng: #DuAn (từ Dim_Project), Fact_Project_Delivery, Fact_Project_Risk
   ===================================================================== */

/* ---------------------------------------------------------------------
   BQ 2.1. Hiện có bao nhiêu dự án đang được triển khai?
   KPI    : Total Project Count; Active Project Count
   Cách   : Đếm tất cả dự án; đếm dự án có Project_status = 'Open'.
   --------------------------------------------------------------------- */
SELECT  COUNT(*)                                                       AS Total_project_count,
        SUM(CASE WHEN Project_status = 'Open'      THEN 1 ELSE 0 END)  AS Active_project_count,
        SUM(CASE WHEN Project_status = 'Completed' THEN 1 ELSE 0 END)  AS Completed_project_count
FROM    #DuAn;

/* ---------------------------------------------------------------------
   BQ 2.2. Tỷ lệ dự án đúng hạn và trễ hạn là bao nhiêu?
   KPI    : Delayed Project Rate; On-time Project Rate
   Cách   : Tính chung, rồi tách riêng nhóm đã hoàn thành và nhóm đang mở
            (dùng GROUPING SETS để ra cả dòng tổng).
   --------------------------------------------------------------------- */
SELECT  ISNULL(Project_status, N'TẤT CẢ')                                   AS Nhom_du_an,
        COUNT(*)                                                            AS So_du_an,
        SUM(Is_delayed)                                                     AS So_tre_han,
        COUNT(*) - SUM(Is_delayed)                                          AS So_dung_han,
        CAST(100.0 * SUM(Is_delayed) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2)) AS Delayed_rate_pct,
        CAST(100.0 * (COUNT(*) - SUM(Is_delayed)) / NULLIF(COUNT(*), 0)
             AS DECIMAL(6,2))                                               AS On_time_rate_pct
FROM    #DuAn
GROUP BY GROUPING SETS ((Project_status), ());

-- 2.2b. Tỷ lệ trễ hạn theo loại công trình (Phát hiện 1 / chẩn đoán 6.2.2)
SELECT  Project_type,
        COUNT(*)                                                            AS So_du_an,
        SUM(Is_delayed)                                                     AS So_tre_han,
        CAST(100.0 * SUM(Is_delayed) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2)) AS Delayed_rate_pct,
        CAST(100.0 * SUM(Is_delayed) / NULLIF(SUM(SUM(Is_delayed)) OVER (), 0)
             AS DECIMAL(6,2))                                               AS Ty_trong_trong_tong_tre_pct
FROM    #DuAn
GROUP BY Project_type
ORDER BY Delayed_rate_pct DESC;

-- 2.2c. Tỷ lệ trễ hạn theo nhãn mức độ rủi ro (Phát hiện 2)
SELECT  Risk_bank,
        COUNT(*)                                                            AS So_du_an,
        SUM(Is_delayed)                                                     AS So_tre_han,
        CAST(100.0 * SUM(Is_delayed) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2)) AS Delayed_rate_pct
FROM    #DuAn
GROUP BY Risk_bank
ORDER BY Delayed_rate_pct DESC;

/* ---------------------------------------------------------------------
   BQ 2.3. Những dự án nào đang bị trễ tiến độ và số ngày trễ là bao nhiêu?
   KPI    : Delayed Project Count; Delay Days; Top 5 Delayed Projects
   Cách   : Delay_days đã tính sẵn trong #DuAn. Lấy 5 dự án trễ nhiều nhất.
   --------------------------------------------------------------------- */
-- 2.3a. Số dự án trễ hạn (tổng và riêng nhóm đang mở)
SELECT  SUM(Is_delayed)                                                     AS Delayed_project_count,
        SUM(CASE WHEN Is_delayed = 1 AND Project_status = 'Open' THEN 1 ELSE 0 END) AS Dang_mo_tre_han
FROM    #DuAn;

-- 2.3b. Top 5 dự án trễ nhiều ngày nhất
SELECT  TOP (5)
        Project_key, Project_name, Construction_name, Project_type,
        Project_status, Risk_bank, Expected_end_date, Ngay_so_sanh, Delay_days
FROM    #DuAn
WHERE   Is_delayed = 1
ORDER BY Delay_days DESC;

/* ---------------------------------------------------------------------
   BQ 2.4. Những bộ môn nào có nhiều lần chỉnh sửa vượt ngưỡng cảnh báo,
           gây ảnh hưởng đến tiến độ dự án?
   KPI    : Revision Count by Custom_discipline; Warning Revision Count;
            Average Revision per Task
   Cách   : Tổng Custom_revision_no theo bộ môn; tổng Custom_revision_no của các công việc
            có Custom_revision_no >= 4; trung bình vòng sửa / công việc.
            Tính cho toàn bộ dự án và riêng nhóm dự án trễ / đúng hạn.
   --------------------------------------------------------------------- */
SELECT  CASE WHEN GROUPING(da.Is_delayed) = 1 THEN N'TẤT CẢ DỰ ÁN'
             WHEN da.Is_delayed = 1           THEN N'Dự án trễ hạn'
             ELSE N'Dự án đúng hạn' END                                         AS Nhom_du_an,
        t.Custom_discipline                                                           AS Bo_mon,
        COUNT(*)                                                                AS So_cong_viec,
        SUM(t.Custom_revision_no)                                                      AS Revision_count,
        SUM(CASE WHEN t.Custom_revision_no >= 4 THEN t.Custom_revision_no ELSE 0 END)         AS Warning_revision_count,
        SUM(CASE WHEN t.Custom_revision_no >= 4 THEN 1 ELSE 0 END)                     AS So_cong_viec_vuot_nguong,
        CAST(1.0 * SUM(t.Custom_revision_no) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2))    AS Avg_revision_per_task
FROM    dbo.Fact_Project_Delivery AS t
JOIN    #DuAn AS da ON da.Project_key = t.Project_key
GROUP BY GROUPING SETS ((t.Custom_discipline), (da.Is_delayed, t.Custom_discipline))
ORDER BY Nhom_du_an, Warning_revision_count DESC;

/* ---------------------------------------------------------------------
   BQ 2.5. Trong các dự án có ghi nhận vướng mắc, loại vướng mắc nào
           xuất hiện thường xuyên nhất?
   KPI    : Risk Count by Type; Delayed Rate by Risk Type
   Cách   : Loại vướng mắc = Risk_title.
            Risk count = số lần ghi nhận; Delayed rate = số dự án trễ có loại
            vướng mắc đó / số dự án có loại vướng mắc đó.
   --------------------------------------------------------------------- */
-- 2.5a. Tổng quan
SELECT  COUNT(*)                         AS Tong_vuong_mac,
        COUNT(DISTINCT r.Project_key)    AS So_du_an_co_vuong_mac,
        COUNT(DISTINCT CASE WHEN da.Is_delayed = 1 THEN r.Project_key END) AS So_du_an_tre_co_vuong_mac
FROM    dbo.Fact_Project_Risk AS r
JOIN    #DuAn AS da ON da.Project_key = r.Project_key;

-- 2.5b. Theo loại vướng mắc
SELECT  r.Risk_title                                                           AS Loai_vuong_mac,
        COUNT(*)                                                               AS Risk_count,
        SUM(CASE WHEN da.Is_delayed = 1 THEN 1 ELSE 0 END)                     AS Risk_count_o_du_an_tre,
        COUNT(DISTINCT r.Project_key)                                          AS So_du_an_ghi_nhan,
        COUNT(DISTINCT CASE WHEN da.Is_delayed = 1 THEN r.Project_key END)     AS So_du_an_tre,
        CAST(100.0 * COUNT(DISTINCT CASE WHEN da.Is_delayed = 1 THEN r.Project_key END)
             / NULLIF(COUNT(DISTINCT r.Project_key), 0) AS DECIMAL(6,2))       AS Delayed_rate_pct
FROM    dbo.Fact_Project_Risk AS r
JOIN    #DuAn AS da ON da.Project_key = r.Project_key
GROUP BY r.Risk_title
ORDER BY Risk_count DESC, Delayed_rate_pct DESC;


/* =====================================================================
   PHẦN 3. NHÓM QUẢN TRỊ PHÂN CÔNG NHÂN SỰ
   Bảng dùng: Fact_Effort, Dim_Employee, Dim_Date, #NhanSuThang
   ===================================================================== */

/* ---------------------------------------------------------------------
   BQ 3.1. Doanh nghiệp đang phân công bao nhiêu nhân sự và bao nhiêu lượt công việc?
   KPI    : Employee Count; Assignment Count
   Cách   : Đếm nhân sự khác nhau có trong Fact_Effort; đếm số phân công,
            tách đã đóng / đang thực hiện.
   --------------------------------------------------------------------- */
SELECT  COUNT(DISTINCT fe.Employee_key)                                   AS Employee_count,
        COUNT(DISTINCT e.Department_key)                                 AS So_phong_ban,
        COUNT(*)                                                          AS Assignment_count,
        SUM(CASE WHEN fe.Actual_close_date IS NOT NULL THEN 1 ELSE 0 END) AS Da_dong,
        SUM(CASE WHEN fe.Actual_close_date IS NULL     THEN 1 ELSE 0 END) AS Dang_thuc_hien
FROM    dbo.Fact_Effort  AS fe
JOIN    dbo.Dim_Employee AS e ON e.Employee_key = fe.Employee_key;

/* ---------------------------------------------------------------------
   BQ 3.2. Mức độ phân bổ thời gian trung bình của nhân sự là bao nhiêu?
   KPI    : Average Monthly Workload %
   Cách   : Trung bình của tổng Workload % theo từng nhân sự trong từng tháng.
   --------------------------------------------------------------------- */
SELECT  COUNT(*)                                       AS So_nhan_su_thang,
        CAST(AVG(1.0 * Workload_pct) AS DECIMAL(6,1))  AS Avg_monthly_workload_pct,
        MIN(Workload_pct)                              AS Workload_thap_nhat,
        MAX(Workload_pct)                              AS Workload_cao_nhat
FROM    #NhanSuThang;

-- 3.2b. Theo tháng (xem xu hướng)
SELECT  Nam, Thang,
        COUNT(*)                                       AS So_nhan_su,
        CAST(AVG(1.0 * Workload_pct) AS DECIMAL(6,1))  AS Avg_workload_pct,
        SUM(Is_overload)                               AS So_qua_tai
FROM    #NhanSuThang
GROUP BY Nam, Thang
ORDER BY Nam, Thang;

/* ---------------------------------------------------------------------
   BQ 3.3. Có bao nhiêu trường hợp quá tải và tập trung ở đâu?
   KPI    : Overload Cases; Overload Rate; Overload Cases by Department
   Cách   : Trường hợp quá tải = nhân sự-tháng có tổng Workload % > 100.
   --------------------------------------------------------------------- */
-- 3.3a. Tổng quan
SELECT  SUM(Is_overload)                                                     AS Overload_cases,
        COUNT(*)                                                             AS Tong_nhan_su_thang,
        CAST(100.0 * SUM(Is_overload) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2)) AS Overload_rate_pct,
        COUNT(DISTINCT CASE WHEN Is_overload = 1 THEN Employee_key END)      AS So_nhan_su_tung_qua_tai,
        COUNT(DISTINCT Employee_key)                                         AS Tong_nhan_su
FROM    #NhanSuThang;

-- 3.3b. Theo phòng ban
select * from #NhanSuThang
SELECT 
        SUM(Is_overload)                                                     AS Overload_cases,
        COUNT(*)                                                             AS So_nhan_su_thang,
        CAST(100.0 * SUM(Is_overload) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2)) AS Overload_rate_pct
FROM    #NhanSuThang
ORDER BY Overload_cases DESC;

-- 3.3c. Theo tháng
SELECT  Nam, Thang, SUM(Is_overload) AS Overload_cases
FROM    #NhanSuThang
GROUP BY Nam, Thang
ORDER BY Overload_cases DESC, Nam, Thang;

/* ---------------------------------------------------------------------
   BQ 3.4. Những nhân sự nào thường xuyên quá tải?
   KPI    : Overload Frequency by Employee; Concurrent Project Count
   Cách   : Đếm số tháng quá tải của từng nhân sự; số dự án và số phân công
            đồng thời trong tháng.
   --------------------------------------------------------------------- */
-- 3.4a. Tần suất quá tải theo nhân sự
SELECT  Employee_key, Employee_name,
        SUM(Is_overload)                                   AS So_thang_qua_tai,
        MAX(Workload_pct)                                  AS Workload_cao_nhat,
        MAX(So_du_an)                                      AS So_du_an_dong_thoi_max,
        MAX(So_phan_cong)                                  AS So_phan_cong_max
FROM    #NhanSuThang
GROUP BY Employee_key, Employee_name
HAVING  SUM(Is_overload) > 0
ORDER BY So_thang_qua_tai DESC, Workload_cao_nhat DESC;

-- 3.4b. Chi tiết theo tháng của nhân sự quá tải nhiều nhất (ví dụ Bùi Hữu Nga)
SELECT  Employee_name, Nam, Thang, So_phan_cong, So_du_an, Workload_pct, Is_overload
FROM    #NhanSuThang
WHERE   Employee_key IN (SELECT TOP (1) WITH TIES Employee_key
                         FROM   #NhanSuThang
                         GROUP BY Employee_key
                         ORDER BY SUM(Is_overload) DESC, MAX(Workload_pct) DESC)
ORDER BY Nam, Thang;

-- 3.4c. Quá tải theo số dự án đồng thời trong tháng (Concurrent Project Count)
SELECT  CASE WHEN So_du_an >= 5 THEN N'Từ 5 trở lên' ELSE CAST(So_du_an AS NVARCHAR(10)) END AS So_du_an_trong_thang,
        COUNT(*)                                                             AS So_nhan_su_thang,
        SUM(Is_overload)                                                     AS So_qua_tai,
        CAST(100.0 * SUM(Is_overload) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2)) AS Ty_le_qua_tai_pct,
        CAST(AVG(1.0 * Workload_pct) AS DECIMAL(6,1))                        AS Avg_workload_pct
FROM    #NhanSuThang
GROUP BY CASE WHEN So_du_an >= 5 THEN N'Từ 5 trở lên' ELSE CAST(So_du_an AS NVARCHAR(10)) END
ORDER BY So_du_an_trong_thang;

-- 3.4d. Quá tải theo số phân công trong tháng (bản sửa theo lượt phân công)
SELECT  CASE WHEN So_phan_cong >= 5 THEN N'Từ 5 trở lên' ELSE CAST(So_phan_cong AS NVARCHAR(10)) END AS So_phan_cong_trong_thang,
        COUNT(*)                                                             AS So_nhan_su_thang,
        SUM(Is_overload)                                                     AS So_qua_tai,
        CAST(100.0 * SUM(Is_overload) / NULLIF(COUNT(*), 0) AS DECIMAL(6,2)) AS Ty_le_qua_tai_pct,
        CAST(AVG(1.0 * Workload_pct) AS DECIMAL(6,1))                        AS Avg_workload_pct
FROM    #NhanSuThang
GROUP BY CASE WHEN So_phan_cong >= 5 THEN N'Từ 5 trở lên' ELSE CAST(So_phan_cong AS NVARCHAR(10)) END
ORDER BY So_phan_cong_trong_thang;

/* ---------------------------------------------------------------------
   BQ 3.5. Giờ công thực tế so với kế hoạch như thế nào?
   KPI    : Planned Hours; Actual Hours; Effort Variance; Actual-to-Planned Ratio
   Cách   : Chỉ tính các phân công đã đóng (Actual_close_date NOT NULL),
            vì phân công đang thực hiện chưa có giờ thực tế.
   --------------------------------------------------------------------- */
-- 3.5a. Toàn doanh nghiệp
SELECT  SUM(fe.Planned_hours)                                                       AS Planned_hours,
        SUM(fe.Actual_hours)                                                        AS Actual_hours,
        SUM(fe.Actual_hours) - SUM(fe.Planned_hours)                                AS Effort_variance,
        CAST(100.0 * SUM(fe.Actual_hours) / NULLIF(SUM(fe.Planned_hours), 0) AS DECIMAL(6,2)) AS Actual_to_planned_pct
FROM    dbo.Fact_Effort AS fe
WHERE   fe.Actual_close_date IS NOT NULL;

-- 3.5b. Theo nhân sự
SELECT  e.Employee_name, e.Department_key,
        SUM(fe.Planned_hours)                                                       AS Planned_hours,
        SUM(fe.Actual_hours)                                                        AS Actual_hours,
        SUM(fe.Actual_hours) - SUM(fe.Planned_hours)                                AS Effort_variance,
        CAST(100.0 * SUM(fe.Actual_hours) / NULLIF(SUM(fe.Planned_hours), 0) AS DECIMAL(6,2)) AS Actual_to_planned_pct
FROM    dbo.Fact_Effort  AS fe
JOIN    dbo.Dim_Employee AS e ON e.Employee_key = fe.Employee_key
WHERE   fe.Actual_close_date IS NOT NULL
GROUP BY e.Employee_name, e.Department_key
ORDER BY Effort_variance DESC;

-- 3.5c. Theo vai trò / hạng mục công việc (cột Role của Fact_Effort)
SELECT  fe.Role,
        SUM(fe.Planned_hours)                                                       AS Planned_hours,
        SUM(fe.Actual_hours)                                                        AS Actual_hours,
        CAST(100.0 * SUM(fe.Actual_hours) / NULLIF(SUM(fe.Planned_hours), 0) AS DECIMAL(6,2)) AS Actual_to_planned_pct
FROM    dbo.Fact_Effort AS fe
WHERE   fe.Actual_close_date IS NOT NULL
GROUP BY fe.Role
ORDER BY Actual_to_planned_pct DESC;

-- 3.5d. So sánh mức vượt giờ ở tháng quá tải và tháng bình thường
SELECT  CASE WHEN nst.Is_overload = 1 THEN N'Tháng quá tải' ELSE N'Tháng bình thường' END AS Nhom_thang,
        SUM(fe.Planned_hours) AS Planned_hours,
        SUM(fe.Actual_hours)  AS Actual_hours,
        CAST(100.0 * SUM(fe.Actual_hours) / NULLIF(SUM(fe.Planned_hours), 0) AS DECIMAL(6,2)) AS Actual_to_planned_pct
FROM    dbo.Fact_Effort AS fe
JOIN    dbo.Dim_Date    AS d   ON d.Date_key = fe.Start_date
JOIN    #NhanSuThang    AS nst ON nst.Employee_key = fe.Employee_key
                              AND nst.Nam = d.[Year] AND nst.Thang = d.MonthNumber
WHERE   fe.Actual_close_date IS NOT NULL
GROUP BY CASE WHEN nst.Is_overload = 1 THEN N'Tháng quá tải' ELSE N'Tháng bình thường' END;




