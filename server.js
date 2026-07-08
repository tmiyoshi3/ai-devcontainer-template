const express = require("express");
const oracledb = require("oracledb");
const path = require("path");

const app = express();
const PORT = 3200;

const dbConfig = {
  user: process.env.ORACLE_USER || "system",
  password: process.env.ORACLE_PASSWORD || "oracle",
  connectString: process.env.ORACLE_CONNECT_STRING || "oracle:1521/FREEPDB1",
};

async function waitForDb(maxRetries = 30, intervalMs = 3000) {
  for (let i = 1; i <= maxRetries; i++) {
    try {
      const conn = await oracledb.getConnection(dbConfig);
      await conn.close();
      console.log("Database is ready");
      return;
    } catch {
      console.log(`Waiting for database... (${i}/${maxRetries})`);
      await new Promise((r) => setTimeout(r, intervalMs));
    }
  }
  throw new Error("Database did not become available");
}

async function initDb() {
  const conn = await oracledb.getConnection(dbConfig);
  try {
    // Check if table exists
    const result = await conn.execute(
      `SELECT COUNT(*) AS cnt FROM user_tables WHERE table_name = 'EMPLOYEES'`
    );
    if (result.rows[0][0] > 0) return;

    await conn.execute(`
      CREATE TABLE employees (
        id    NUMBER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        name  VARCHAR2(100),
        dept  VARCHAR2(100),
        email VARCHAR2(200)
      )
    `);

    const rows = [
      ["Tanaka Taro", "Engineering", "tanaka@example.com"],
      ["Suzuki Hanako", "Marketing", "suzuki@example.com"],
      ["Sato Jiro", "Sales", "sato@example.com"],
      ["Yamamoto Yuki", "Engineering", "yamamoto@example.com"],
      ["Ito Sakura", "HR", "ito@example.com"],
    ];
    for (const [name, dept, email] of rows) {
      await conn.execute(
        `INSERT INTO employees (name, dept, email) VALUES (:1, :2, :3)`,
        [name, dept, email]
      );
    }
    await conn.commit();
    console.log("Table created and seeded");
  } finally {
    await conn.close();
  }
}

app.use(express.static(path.join(__dirname, "public")));

app.get("/api/employees", async (_req, res) => {
  let conn;
  try {
    conn = await oracledb.getConnection(dbConfig);
    const result = await conn.execute(`SELECT id, name, dept, email FROM employees ORDER BY id`, [], { outFormat: oracledb.OUT_FORMAT_OBJECT });
    res.json(result.rows);
  } catch (err) {
    res.status(500).json({ error: err.message });
  } finally {
    if (conn) await conn.close();
  }
});

(async () => {
  await waitForDb();
  await initDb();
  app.listen(PORT, () => console.log(`Server running on port ${PORT}`));
})();
