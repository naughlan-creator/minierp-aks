using Microsoft.EntityFrameworkCore.Migrations;

#nullable disable

namespace MiniErp.Api.Data.Migrations
{
    /// <inheritdoc />
    public partial class ExpandCustomerPoNumber : Migration
    {
        /// <inheritdoc />
        protected override void Up(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.AddColumn<string>(
                name: "CustomerPoNumber",
                table: "SalesOrders",
                type: "nvarchar(35)",
                maxLength: 35,
                nullable: true);
            
            // Backfill existing rows so the new column is complete from the start.
            // Idempotent: only fills gaps, so it's safe to re-run.
            migrationBuilder.Sql(
                "UPDATE SalesOrders SET CustomerPoNumber = CustomerReference " +
                "WHERE CustomerPoNumber IS NULL AND CustomerReference IS NOT NULL;");
        }

        /// <inheritdoc />
        protected override void Down(MigrationBuilder migrationBuilder)
        {
            migrationBuilder.DropColumn(
                name: "CustomerPoNumber",
                table: "SalesOrders");
        }
    }
}
