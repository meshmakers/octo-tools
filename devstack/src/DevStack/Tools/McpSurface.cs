using Meshmakers.Octo.DevStack.Runtime;
using ModelContextProtocol.Server;

namespace Meshmakers.Octo.DevStack.Tools;

/// <summary>
///     The MCP server of the daemon in one place (Program.cs and the protocol test use it): server info and instructions, the
///     streamable HTTP transport with the agent view (<c>/mcp?view=agent</c>, <see cref="AgentView"/>), every tool and prompt of
///     this assembly, the call-tool filter that names binding errors (<see cref="ArgumentErrors"/>), and the operations the long
///     tool calls run as (<see cref="LongOperations"/>, on the daemon's lifetime, not on the caller's call).
/// </summary>
internal static class McpSurface
{
    public static IMcpServerBuilder AddDevStackMcp(this IServiceCollection services) =>
        services.AddSingleton(sp => new LongOperations(sp.GetRequiredService<IHostApplicationLifetime>().ApplicationStopping,
                sp.GetRequiredService<ILogger<LongOperations>>()))
            .AddMcpServer(options =>
            {
                options.ServerInfo = new() { Name = "octo-devstack", Version = typeof(McpSurface).Assembly.GetName().Version?.ToString() ?? "0.0.0" };
                options.ServerInstructions = ServerInstructions.Text;
            })
            .WithHttpTransport(transport => transport.ConfigureSessionOptions = AgentView.Configure)
            .WithToolsFromAssembly(typeof(McpSurface).Assembly)
            .WithPromptsFromAssembly(typeof(McpSurface).Assembly)
            .WithRequestFilters(filters => filters.AddCallToolFilter(ArgumentErrors.Filter));
}
